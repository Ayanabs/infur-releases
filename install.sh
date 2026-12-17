#!/usr/bin/env sh
# Infur one-line auto-configuring installer (Linux / macOS):
#   curl -fsSL https://raw.githubusercontent.com/Ayanabs/infur-releases/main/install.sh | sh
#
# Environment overrides:
#   INFUR_VERSION         Release tag, e.g. "v0.1.3" (default: latest)
#   INFUR_INSTALL_DIR     Destination directory for `infur`
#   INFUR_DATA_DIR        Data directory for PTX kernels (default: ~/.local/share/infur)
#   INFUR_CONFIG_DIR      Config directory (default: ~/.config/infur)
#   INFUR_CUDA            auto | 1 | 0 (default: auto)
#   INFUR_NO_MODIFY_PATH  Set to 1 to skip updating ~/.bashrc / ~/.zshrc / ~/.profile

set -eu

INFUR_REPO="Ayanabs/infur-releases"
INFUR_VERSION="${INFUR_VERSION:-latest}"
INFUR_CUDA="${INFUR_CUDA:-auto}"
INFUR_DATA_DIR="${INFUR_DATA_DIR:-$HOME/.local/share/infur}"
INFUR_CONFIG_DIR="${INFUR_CONFIG_DIR:-$HOME/.config/infur}"
INFUR_NO_MODIFY_PATH="${INFUR_NO_MODIFY_PATH:-0}"

log()  { printf '[infur] %s\n' "$*"; }
warn() { printf '[infur] WARN: %s\n' "$*" >&2; }
die()  { printf '[infur] ERROR: %s\n' "$*" >&2; exit 1; }

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

detect_os() {
    case "$(uname -s)" in
        Linux*)  echo "linux" ;;
        Darwin*) echo "darwin" ;;
        *)       die "Unsupported OS: $(uname -s). Infur supports Linux and macOS." ;;
    esac
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   echo "x86_64" ;;
        aarch64|arm64)  echo "aarch64" ;;
        *)              die "Unsupported CPU architecture: $(uname -m)" ;;
    esac
}

detect_cpu_simd() {
    if [ "$OS" = "linux" ] && [ -r /proc/cpuinfo ]; then
        if grep -q -m1 'avx512f' /proc/cpuinfo 2>/dev/null; then
            echo "avx512"
        elif grep -q -m1 'avx2' /proc/cpuinfo 2>/dev/null; then
            echo "avx2"
        elif [ "$ARCH" = "aarch64" ]; then
            echo "neon"
        else
            echo "scalar"
        fi
    elif [ "$OS" = "darwin" ]; then
        if [ "$ARCH" = "aarch64" ]; then
            echo "neon"
        elif sysctl -n machdep.cpu.leaf7_features 2>/dev/null | grep -qi 'AVX2'; then
            echo "avx2"
        else
            echo "scalar"
        fi
    else
        echo "unknown"
    fi
}

detect_ram_gb() {
    if [ "$OS" = "linux" ] && [ -r /proc/meminfo ]; then
        awk '/MemTotal:/ { printf "%.1f", $2 / 1048576 }' /proc/meminfo
    elif [ "$OS" = "darwin" ] && command -v sysctl >/dev/null 2>&1; then
        sysctl -n hw.memsize 2>/dev/null | awk '{ printf "%.1f", $1 / 1073741824 }'
    else
        echo "0.0"
    fi
}

detect_gpu() {
    HAS_CUDA=0
    GPU_COUNT=0
    GPU_NAME="none"
    GPU_SM="none"
    GPU_VRAM_GB="0.0"
    GPU_TOTAL_VRAM_GB="0.0"
    VRAM_BUDGET_GB="0.0"

    if [ "$INFUR_CUDA" = "0" ]; then
        return
    fi

    if [ "$OS" = "linux" ] && command -v nvidia-smi >/dev/null 2>&1; then
        gpu_lines="$(nvidia-smi --query-gpu=name,compute_cap,memory.total --format=csv,noheader,nounits 2>/dev/null || true)"
        if [ -n "$gpu_lines" ]; then
            HAS_CUDA=1
            GPU_COUNT="$(printf '%s\n' "$gpu_lines" | grep -c '[^[:space:]]' || echo 1)"
            gpu_line="$(printf '%s\n' "$gpu_lines" | head -n 1)"
            GPU_NAME="$(printf '%s' "$gpu_line" | awk -F',' '{gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1}')"
            cap="$(printf '%s' "$gpu_line" | awk -F',' '{gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2}')"
            vram_mib="$(printf '%s' "$gpu_line" | awk -F',' '{gsub(/^[ \t]+|[ \t]+$/, "", $3); print $3}')"
            total_vram_mib="$(printf '%s\n' "$gpu_lines" | awk -F',' '{gsub(/^[ \t]+|[ \t]+$/, "", $3); s += $3} END {print s}')"

            if [ -n "$cap" ]; then
                GPU_SM="sm_$(printf '%s' "$cap" | tr -d '.')"
            else
                GPU_SM="sm_75"
            fi

            if [ -n "$vram_mib" ]; then
                GPU_VRAM_GB="$(awk -v m="$vram_mib" 'BEGIN { printf "%.1f", m / 1024.0 }')"
                GPU_TOTAL_VRAM_GB="$(awk -v m="$total_vram_mib" 'BEGIN { printf "%.1f", m / 1024.0 }')"
                # Sum ~90% safe VRAM headroom across all detected GPUs (e.g. 2x 15 GB T4 -> 27.0 GB)
                VRAM_BUDGET_GB="$(printf '%s\n' "$gpu_lines" | awk -F',' '
                    {
                        gsub(/^[ \t]+|[ \t]+$/, "", $3);
                        if ($3 + 0 > 0) {
                            gb = ($3 + 0) / 1024.0;
                            b = gb * 0.90;
                            if (gb >= 8.0 && (gb - b) < 1.0) b = gb - 1.0;
                            if (b < 1.0) b = gb * 0.80;
                            sum += int(b * 10.0) / 10.0;
                        }
                    }
                    END { printf "%.1f", sum }
                ')"
            fi
            return
        fi
    fi

    if [ "$INFUR_CUDA" = "1" ] || { [ "$OS" = "linux" ] && [ -e /dev/nvidiactl ]; }; then
        HAS_CUDA=1
        GPU_COUNT=1
        GPU_NAME="NVIDIA GPU (driver detected)"
        GPU_SM="sm_75"
        VRAM_BUDGET_GB="14.0"
    fi
}

choose_install_dir() {
    if [ -n "${INFUR_INSTALL_DIR:-}" ]; then
        echo "$INFUR_INSTALL_DIR"
        return
    fi
    if [ "$(id -u)" -eq 0 ] || [ -w /usr/local/bin ]; then
        echo "/usr/local/bin"
    elif command -v sudo >/dev/null 2>&1 && [ -t 0 ]; then
        echo "/usr/local/bin"
    else
        echo "$HOME/.local/bin"
    fi
}

install_binary() {
    src_bin="$1"
    dest_dir="$2"
    dest_bin="${dest_dir}/infur"

    if [ -d "$dest_dir" ] && [ -w "$dest_dir" ]; then
        cp "$src_bin" "$dest_bin"
        chmod 755 "$dest_bin"
    elif [ ! -e "$dest_dir" ] && mkdir -p "$dest_dir" 2>/dev/null; then
        cp "$src_bin" "$dest_bin"
        chmod 755 "$dest_bin"
    elif command -v sudo >/dev/null 2>&1; then
        log "Installing to ${dest_dir} (requires sudo)..."
        sudo mkdir -p "$dest_dir"
        sudo cp "$src_bin" "$dest_bin"
        sudo chmod 755 "$dest_bin"
    else
        fallback="$HOME/.local/bin"
        warn "Cannot write to ${dest_dir}; installing to ${fallback} instead."
        mkdir -p "$fallback"
        cp "$src_bin" "${fallback}/infur"
        chmod 755 "${fallback}/infur"
        INSTALL_DIR="$fallback"
    fi
}

verify_sha256() {
    file="$1"
    sha_file="$2"
    expected="$(awk '{print $1}' "$sha_file")"
    if command -v sha256sum >/dev/null 2>&1; then
        actual="$(sha256sum "$file" | awk '{print $1}')"
    elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 256 "$file" | awk '{print $1}')"
    else
        warn "No sha256sum/shasum found; skipping checksum verification."
        return 0
    fi
    [ "$expected" = "$actual" ] || die "SHA256 mismatch for ${file} (expected ${expected}, got ${actual})"
}

download_and_install() {
    if [ "$OS" = "darwin" ] && [ "$ARCH" = "aarch64" ]; then
        asset="infur-darwin-arm64.tar.gz"
    elif [ "$OS" = "linux" ] && [ "$ARCH" = "x86_64" ] && [ "$HAS_CUDA" -eq 1 ]; then
        asset="infur-linux-x86_64-cuda.tar.gz"
    else
        asset="infur-${OS}-${ARCH}.tar.gz"
    fi

    if [ "$INFUR_VERSION" = "latest" ]; then
        base_url="https://github.com/${INFUR_REPO}/releases/latest/download"
    else
        base_url="https://github.com/${INFUR_REPO}/releases/download/${INFUR_VERSION}"
    fi

    tar_url="${base_url}/${asset}"
    sha_url="${tar_url}.sha256"

    log "Downloading ${asset}..."
    curl -fsSL -o "${TMP_DIR}/${asset}" "$tar_url" \
        || die "Failed to download ${tar_url}. Check that a release exists for ${OS}/${ARCH}."

    if curl -fsSL -o "${TMP_DIR}/${asset}.sha256" "$sha_url" 2>/dev/null; then
        verify_sha256 "${TMP_DIR}/${asset}" "${TMP_DIR}/${asset}.sha256"
        log "SHA256 checksum verified."
    fi

    mkdir -p "${TMP_DIR}/extract"
    tar -xzf "${TMP_DIR}/${asset}" -C "${TMP_DIR}/extract"

    bin_path="$(find "${TMP_DIR}/extract" -type f -name infur | head -n 1)"
    [ -n "$bin_path" ] || die "Release archive ${asset} did not contain an 'infur' binary."

    install_binary "$bin_path" "$INSTALL_DIR"

    if [ -d "${TMP_DIR}/extract/ptx" ] && ls "${TMP_DIR}/extract/ptx/"*.ptx >/dev/null 2>&1; then
        mkdir -p "${INFUR_DATA_DIR}/ptx"
        cp "${TMP_DIR}/extract/ptx/"*.ptx "${INFUR_DATA_DIR}/ptx/"
        PTX_INSTALLED=1
    fi
}

write_auto_config() {
    mkdir -p "$INFUR_CONFIG_DIR"

    if [ "$HAS_CUDA" -eq 1 ]; then
        INFUR_BACKEND="cuda-hybrid"
        INFUR_RECOMMENDED_CHAT_FLAGS="--tmac"
        INFUR_RECOMMENDED_SERVE_FLAGS="--vram-budget-gb ${VRAM_BUDGET_GB} --tmac"
    else
        INFUR_BACKEND="cpu"
        INFUR_RECOMMENDED_CHAT_FLAGS="--q4-all"
        INFUR_RECOMMENDED_SERVE_FLAGS=""
    fi

    env_file="${INFUR_CONFIG_DIR}/env"
    cat > "$env_file" <<EOF
# Auto-generated by Infur installer
export INFUR_BACKEND="${INFUR_BACKEND}"
export INFUR_CPU_SIMD="${CPU_SIMD}"
export INFUR_GPU_COUNT="${GPU_COUNT}"
export INFUR_CUDA_ARCH="${GPU_SM}"
export INFUR_VRAM_BUDGET_GB="${VRAM_BUDGET_GB}"
export INFUR_RECOMMENDED_CHAT_FLAGS="${INFUR_RECOMMENDED_CHAT_FLAGS}"
export INFUR_RECOMMENDED_SERVE_FLAGS="${INFUR_RECOMMENDED_SERVE_FLAGS}"
EOF

    if [ "$PTX_INSTALLED" -eq 1 ]; then
        printf 'export INFUR_PTX_DIR="%s/ptx"\n' "$INFUR_DATA_DIR" >> "$env_file"
    fi

    case ":${PATH}:" in
        *":${INSTALL_DIR}:"*) ;;
        *) printf 'export PATH="%s:$PATH"\n' "$INSTALL_DIR" >> "$env_file" ;;
    esac

    "${INSTALL_DIR}/infur" hw-probe > "${INFUR_CONFIG_DIR}/hardware.json" 2>/dev/null \
        || rm -f "${INFUR_CONFIG_DIR}/hardware.json"

    if [ "$INFUR_NO_MODIFY_PATH" != "1" ]; then
        source_line=". \"${env_file}\""
        for rc in "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.profile"; do
            if [ -f "$rc" ] && [ -w "$rc" ]; then
                if ! grep -Fq "${env_file}" "$rc" 2>/dev/null; then
                    printf '\n# Infur auto-configured environment\n[ -f "%s" ] && %s\n' "$env_file" "$source_line" >> "$rc"
                fi
            fi
        done
    fi
}

main() {
    need_cmd curl
    need_cmd tar

    OS="$(detect_os)"
    ARCH="$(detect_arch)"
    CPU_SIMD="$(detect_cpu_simd)"
    RAM_GB="$(detect_ram_gb)"
    detect_gpu
    INSTALL_DIR="$(choose_install_dir)"
    PTX_INSTALLED=0

    TMP_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t infur-install)"
    trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

    gpu_desc="${GPU_NAME}"
    if [ "$GPU_COUNT" -gt 1 ]; then
        gpu_desc="${GPU_COUNT}x ${GPU_NAME}"
    fi
    log "Detected hardware: ${OS}/${ARCH} (SIMD=${CPU_SIMD}, RAM=${RAM_GB} GB, GPU=${gpu_desc}, SM=${GPU_SM}, VRAM=${GPU_TOTAL_VRAM_GB} GB total / ${GPU_VRAM_GB} GB per GPU)"
    log "Selected backend: $([ "$HAS_CUDA" -eq 1 ] && echo "CUDA Hybrid" || echo "CPU-Only")"
    log "Target install directory: ${INSTALL_DIR}"

    download_and_install
    write_auto_config

    printf '\n'
    log "Installation & auto-configuration complete!"
    log "  Binary: ${INSTALL_DIR}/infur"
    log "  Config: ${INFUR_CONFIG_DIR}/env"
    log "  Mode:   ${INFUR_BACKEND} (RAM=${RAM_GB} GB, SIMD=${CPU_SIMD}, GPUs=${GPU_COUNT}, VRAM budget=${VRAM_BUDGET_GB} GB total)"
    printf '\n'
    log "Reload your shell (or run: . \"${INFUR_CONFIG_DIR}/env\") and try:"
    if [ "$HAS_CUDA" -eq 1 ]; then
        printf '  infur serve --model-dir <model-dir> %s\n' "$INFUR_RECOMMENDED_SERVE_FLAGS"
        printf '  infur chat  <model-dir> %s\n' "$INFUR_RECOMMENDED_CHAT_FLAGS"
    else
        printf '  infur chat  <model-dir> %s\n' "$INFUR_RECOMMENDED_CHAT_FLAGS"
        printf '  infur serve --model-dir <model-dir>\n'
    fi
}

main "$@"

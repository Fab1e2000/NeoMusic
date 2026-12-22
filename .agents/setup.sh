#!/usr/bin/env bash
set -euo pipefail

SWIFT_VER="6.2.4"

install_linux_tools() {
  if command -v apt-get >/dev/null 2>&1; then
    local pkgs=(
      binutils
      libcurl4-openssl-dev
      libedit2
      libncurses6
      libpython3-dev
      libsqlite3-0
      libxml2-dev
      libz3-dev
      pkg-config
      shellcheck
      tzdata
      unzip
      yamllint
      zlib1g-dev
    )
    local missing=()
    local pkg
    for pkg in "${pkgs[@]}"; do
      if ! dpkg -s "$pkg" >/dev/null 2>&1; then
        missing+=("$pkg")
      fi
    done
    if [ "${#missing[@]}" -gt 0 ]; then
      sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
    fi
  fi

  local swift_dir="$HOME/.local/swift-${SWIFT_VER}"
  mkdir -p "$HOME/.local"
  if [ ! -x "$swift_dir/usr/bin/swift" ]; then
    local arch_suffix=""
    local platform_slug="ubuntu2404"
    case "$(uname -m)" in
      x86_64)
        arch_suffix=""
        platform_slug="ubuntu2404"
        ;;
      aarch64|arm64)
        arch_suffix="-aarch64"
        platform_slug="ubuntu2404-aarch64"
        ;;
      *)
        echo "Unsupported architecture for prebuilt Swift tarball: $(uname -m)" >&2
        return 1
        ;;
    esac
    local archive="swift-${SWIFT_VER}-RELEASE-ubuntu24.04${arch_suffix}"
    local url="https://download.swift.org/swift-${SWIFT_VER}-release/${platform_slug}/swift-${SWIFT_VER}-RELEASE/${archive}.tar.gz"
    local tmp_dir
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' RETURN
    curl -fsSL "$url" | tar -xz -C "$tmp_dir"
    rm -rf "$swift_dir"
    mv "$tmp_dir/$archive" "$swift_dir"
  fi

  ln -sfn "$swift_dir" "$HOME/.local/swift"

  if [ -f "$HOME/.bashrc" ]; then
    sed -i '/case \$- in/,/esac/d' "$HOME/.bashrc" 2>/dev/null || true
  fi
  # shellcheck disable=SC2016
  local path_line='export PATH="$HOME/.local/swift/usr/bin:$PATH"'
  touch "$HOME/.bashrc"
  grep -qxF "$path_line" "$HOME/.bashrc" || echo "$path_line" >> "$HOME/.bashrc"
  export PATH="$HOME/.local/swift/usr/bin:$PATH"
}

configure_git_develop_branch() {
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    return 0
  fi
  if ! git remote get-url origin >/dev/null 2>&1; then
    return 0
  fi
  local fetch_specs
  fetch_specs=$(git config --get-all remote.origin.fetch || true)
  if ! printf '%s\n' "$fetch_specs" | grep -qxF '+refs/heads/*:refs/remotes/origin/*' && \
     ! printf '%s\n' "$fetch_specs" | grep -qxF '+refs/heads/develop:refs/remotes/origin/develop'; then
    git remote set-branches --add origin develop || true
  fi
  git fetch origin develop --quiet || true
}

if [ "$(uname -s)" = "Linux" ]; then
  install_linux_tools
fi

configure_git_develop_branch

python3 --version
if command -v swift >/dev/null 2>&1; then
  swift --version
fi
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck --version | head -n 2
fi
if command -v yamllint >/dev/null 2>&1; then
  yamllint --version
fi

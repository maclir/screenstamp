#!/bin/sh

set -eu

SCREENSTAMP_SOURCE_URL="${SCREENSTAMP_SOURCE_URL:-https://raw.githubusercontent.com/maclir/screenstamp/main/bin/screenstamp}"
SCREENSTAMP_HELPER_URL="${SCREENSTAMP_HELPER_URL:-https://raw.githubusercontent.com/maclir/screenstamp/main/bin/screenstamp-app-helper.swift}"
SCREENSTAMP_MENU_URL="${SCREENSTAMP_MENU_URL:-https://raw.githubusercontent.com/maclir/screenstamp/main/menubar/Screenstamp.swift}"
SCREENSTAMP_MENU_INSTALLER_URL="${SCREENSTAMP_MENU_INSTALLER_URL:-https://raw.githubusercontent.com/maclir/screenstamp/main/menubar/install}"
SCREENSTAMP_BREW="${BREW:-brew}"
SCREENSTAMP_DISPLAYPLACER="${DISPLAYPLACER:-displayplacer}"
SCREENSTAMP_CURL="${CURL:-curl}"
temporary_file=""
temporary_helper=""
temporary_menu_dir=""

die() {
  printf 'screenstamp installer: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [ -n "$temporary_file" ] && [ -f "$temporary_file" ]; then
    rm -f -- "$temporary_file"
  fi
  if [ -n "$temporary_helper" ] && [ -f "$temporary_helper" ]; then
    rm -f -- "$temporary_helper"
  fi
  if [ -n "$temporary_menu_dir" ] && [ -d "$temporary_menu_dir" ]; then
    rm -rf -- "$temporary_menu_dir"
  fi
}

trap cleanup 0
trap 'exit 1' HUP INT TERM

[ "$(uname -s)" = "Darwin" ] || die "macOS is required"
command -v "$SCREENSTAMP_BREW" >/dev/null 2>&1 || \
  die "Homebrew is required: https://brew.sh"

if ! command -v "$SCREENSTAMP_DISPLAYPLACER" >/dev/null 2>&1; then
  printf 'Installing required dependency: displayplacer\n'
  "$SCREENSTAMP_BREW" install displayplacer
fi

if [ -n "${SCREENSTAMP_INSTALL_DIR:-}" ]; then
  install_dir="$SCREENSTAMP_INSTALL_DIR"
else
  install_dir="$("$SCREENSTAMP_BREW" --prefix)/bin"
fi

install -d "$install_dir"

if [ -n "${SCREENSTAMP_SOURCE_FILE:-}" ]; then
  source_file="$SCREENSTAMP_SOURCE_FILE"
  [ -f "$source_file" ] || die "source file does not exist: $source_file"
  source_dir="$(dirname "$source_file")"
  if [ -f "$source_dir/screenstamp-app-helper" ]; then
    install -m 755 "$source_dir/screenstamp-app-helper" "$install_dir/screenstamp-app-helper"
  fi
  if [ -f "$source_dir/screenstamp-app-helper.swift" ]; then
    install -m 755 "$source_dir/screenstamp-app-helper.swift" "$install_dir/screenstamp-app-helper.swift"
  fi
else
  command -v "$SCREENSTAMP_CURL" >/dev/null 2>&1 || die "curl is required"
  temporary_file="$(mktemp "${TMPDIR:-/tmp}/screenstamp.XXXXXX")" || \
    die "could not create a temporary file"
  "$SCREENSTAMP_CURL" -fsSL "$SCREENSTAMP_SOURCE_URL" -o "$temporary_file" || \
    die "could not download Screenstamp"
  source_file="$temporary_file"

  temporary_helper="$(mktemp "${TMPDIR:-/tmp}/screenstamp-helper.XXXXXX")" || true
  if [ -n "$temporary_helper" ] && "$SCREENSTAMP_CURL" -fsSL "$SCREENSTAMP_HELPER_URL" -o "$temporary_helper" 2>/dev/null; then
    install -m 755 "$temporary_helper" "$install_dir/screenstamp-app-helper.swift"
    if command -v swiftc >/dev/null 2>&1; then
      swiftc -O "$temporary_helper" -o "$install_dir/screenstamp-app-helper" 2>/dev/null || true
    fi
  fi
fi

[ -s "$source_file" ] || die "downloaded Screenstamp is empty"
install -m 755 "$source_file" "$install_dir/screenstamp"

if [ "${SCREENSTAMP_MENU:-yes}" != "no" ]; then
  if [ -n "${SCREENSTAMP_SOURCE_FILE:-}" ]; then
    menu_dir="$(dirname "$source_file")/../menubar"
  else
    temporary_menu_dir="$(mktemp -d "${TMPDIR:-/tmp}/screenstamp-menu-source.XXXXXX")" || \
      die "could not create a temporary directory"
    menu_dir="$temporary_menu_dir"
    "$SCREENSTAMP_CURL" -fsSL "$SCREENSTAMP_MENU_URL" -o "$menu_dir/Screenstamp.swift" || \
      die "could not download the menu bar app"
    "$SCREENSTAMP_CURL" -fsSL "$SCREENSTAMP_MENU_INSTALLER_URL" -o "$menu_dir/install" || \
      die "could not download the menu bar installer"
  fi
  /bin/sh "$menu_dir/install" "$menu_dir/Screenstamp.swift" "$install_dir/screenstamp"
fi

printf '\nScreenstamp is ready:\n'
printf '  screenstamp save office\n'
printf '  screenstamp load office\n'
printf '  screenstamp save-displays office\n'
printf '  screenstamp load-displays office\n'
printf '  screenstamp save-apps office\n'
printf '  screenstamp load-apps office\n'
printf '\nPermissions setup:\n'
printf '  Run "screenstamp permissions" to verify Accessibility permissions.\n'
printf '  Screenstamp will automatically open System Settings to the exact pane if needed.\n'

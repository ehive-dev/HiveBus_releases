#!/usr/bin/env bash
set -euo pipefail
umask 022

# BEGIN eHive APT index recovery
# Standalone installer. Only repair confirmed, damaged local APT indexes.
ehive_refresh_indexes() {
  command -v python3 >/dev/null || { echo "APT-Reparatur benötigt Python 3." >&2; return 1; }
  python3 -I -S - <<'PY_APT_INDEX' >&2
import fcntl, lzma, os, subprocess, sys, tempfile
from pathlib import Path

lists = Path("/var/lib/apt/lists")
def stop(message):
    sys.exit("APT-Reparatur abgebrochen: " + message)

def lock_lists():
    # APT uses POSIX record locks. Never delete or replace its lock file.
    fd = os.open(lists / "lock", os.O_RDWR | os.O_NOFOLLOW)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        stop("Paketlisten sind gesperrt.")
    return os.fdopen(fd, "r+")

def corrupt(path):
    try:
        with lzma.open(path) as stream:
            while stream.read(256 * 1024):
                pass
    except (EOFError, lzma.LZMAError):
        return True
    return False

def repair():
    config = subprocess.check_output(["apt-config", "shell", "L", "Dir::State::lists/d"], text=True)
    if config.strip() not in ("L='%s/'" % lists, "L='%s'" % lists) or lists.resolve() != lists:
        stop("abweichendes APT-Verzeichnis.")
    with lock_lists():
        fs = os.statvfs(lists)
        if fs.f_flag & os.ST_RDONLY or fs.f_favail == 0:
            stop("Dateisystem schreibgeschützt oder keine freien Inodes.")
        if fs.f_bavail * fs.f_frsize < 64 * 1024**2:
            stop("weniger als 64 MiB frei.")
        dev = lists.stat().st_dev
        disk = Path("/sys/dev/block/%s:%s" % (os.major(dev), os.minor(dev))).resolve()
        errors = Path("/sys/fs/ext4") / disk.name / "errors_count"
        if errors.exists() and errors.read_text().strip() != "0":
            stop("ext4 meldet Dateisystemfehler.")
        bad = [p for p in lists.iterdir() if p.suffix in (".xz", ".lzma")
               and not p.is_symlink() and p.is_file() and corrupt(p)]
        if not bad:
            stop("keine defekte XZ/LZMA-Paketliste gefunden.")
        backup = Path(tempfile.mkdtemp(prefix="ehive-lists-", dir=lists.parent))
        print("Sichere defekte APT-Listen in", backup, flush=True)
        try:
            for p in bad:
                p.rename(backup / p.name)
        except OSError:
            for old in backup.iterdir():
                old.rename(lists / old.name)
            backup.rmdir()
            raise
    # Release the POSIX lock before APT downloads and verifies new indexes.
    try:
        subprocess.run(["apt-get", "--error-on=any", "update"], check=True, stdin=subprocess.DEVNULL)
    finally:
        with lock_lists():
            complete = True
            for old in backup.iterdir():
                new = lists / old.name
                if not os.path.lexists(new):
                    old.rename(new)
                    complete = False
                elif new.is_file() and not new.is_symlink() and not corrupt(new):
                    old.unlink()
                else:
                    complete = False
            if not any(backup.iterdir()):
                backup.rmdir()
    if not complete:
        stop("Paketlisten konnten nicht vollständig ersetzt werden.")
    print("APT-Paketlisten erfolgreich erneuert und geprüft.")

try:
    repair()
except (OSError, subprocess.CalledProcessError) as error:
    stop(str(error))
PY_APT_INDEX
}

ehive_index_retry=0
ehive_apt_get() {
  local error_log rc
  if [[ " $* " == *" install "* && " $* " != *" --no-remove "* ]]; then set -- --no-remove "$@"; fi
  error_log=$(mktemp /tmp/ehive-apt.XXXXXXXX) || return 1
  # Keep stdout separate and show stderr live, including any dpkg prompts.
  if { apt-get "$@" 2>&1 >&3 | tee "$error_log" >&2; } 3>&1; then
    rc=0
  else
    rc=$?
  fi
  if (( rc == 100 && ehive_index_retry == 0 )) &&
     grep -Eq '^E: lzma_read:.*\((9|10)\)' "$error_log" &&
     ! grep -Eiq 'I/O error|Input/output error|Read-only file system|No space left|Eingabe-/Ausgabefehler|Kein Speicherplatz|schreibgeschützt' "$error_log"; then
    ehive_index_retry=1
    rm -f -- "$error_log"
    echo "APT-Lesefehler. Prüfe komprimierte Paketlisten ..." >&2
    ehive_refresh_indexes || return "$rc"
    # The strict refresh already completed an update. Retry other operations once.
    if [[ " $* " == *" update "* ]]; then return 0; fi
    apt-get "$@"
  else
    rm -f -- "$error_log"
    return "$rc"
  fi
}
# END eHive APT index recovery


# HiveBus Installer/Updater (eHive One / Debian arm64)
#
# Stable:
#   curl -fsSL https://raw.githubusercontent.com/ehive-dev/HiveBus_releases/main/install.sh | sudo bash
# Bestimmte Version:
#   curl -fsSL https://raw.githubusercontent.com/ehive-dev/HiveBus_releases/main/install.sh | sudo bash -s -- --tag v0.3.0

APP_NAME="hivebus"
UNIT="hivebus.service"
REPO="${REPO:-ehive-dev/HiveBus_releases}"
TAG="${TAG:-}"
ARCH_REQ="arm64"
APP_PORT="${HIVEBUS_PORT:-8091}"
lock_timeout=120

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--tag benötigt eine Version." >&2; exit 2; }
      TAG="$2"
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--repo benötigt owner/repo." >&2; exit 2; }
      REPO="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: sudo $0 [--tag vX.Y.Z] [--repo owner/repo]"
      exit 0
      ;;
    *)
      echo "Unbekannter Parameter: $1" >&2
      exit 2
      ;;
  esac
done

info(){ printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
ok(){ printf '\033[1;32m[✓]\033[0m %s\n' "$*"; }
fail(){ printf '\033[1;31m[✗]\033[0m %s\n' "$*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -eq 0 ]] || fail "Bitte als root ausführen (sudo)."
command -v apt-get >/dev/null || fail "apt-get wurde nicht gefunden."
command -v dpkg >/dev/null || fail "dpkg wurde nicht gefunden."
command -v dpkg-deb >/dev/null || fail "dpkg-deb wurde nicht gefunden."
command -v systemctl >/dev/null || fail "systemd wird benötigt."

export DEBIAN_FRONTEND=noninteractive
keep_config=(--no-force-confask,confnew,confdef,confmiss --force-confold)

resume_packages() {
  local pkg state files
  local -a managed=()
  for pkg in hivescope iomanager tunnel-manager; do
    state=$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null) || continue
    [[ $state == unpacked || $state == half-configured ]] || continue
    files=$(dpkg-query --control-show "$pkg" conffiles 2>/dev/null) || continue
    [[ $files == "/etc/default/$pkg" ]] && managed+=("$pkg")
  done
  if (( ${#managed[@]} )); then
    info "Übernehme die Paketvorgaben für die Dienstkonfiguration von: ${managed[*]}"
    dpkg --no-triggers --no-force-confdef,confold --force-confask,confnew,confmiss \
      --configure "${managed[@]}" </dev/null || return $?
  fi
  dpkg "${keep_config[@]}" --configure --pending </dev/null
}

apt_install() {
  local rc diagnostic
  local -a apt_command=(ehive_apt_get -o "DPkg::Lock::Timeout=$lock_timeout")
  local option
  for option in "${keep_config[@]}"; do apt_command+=(-o "Dpkg::Options::=$option"); done
  apt_command+=(--no-remove install -y)
  if "${apt_command[@]}" "$@" </dev/null; then return 0; else rc=$?; fi

  # Check APT's own diagnosis under its normal locks, independently of the UI language.
  diagnostic=$(LC_ALL=C apt-get -o DPkg::Lock::Timeout=0 check 2>&1) || :
  [[ $diagnostic == *"E: dpkg was interrupted, you must manually run '"* ]] || return "$rc"
  info "Setze die unterbrochene Paketkonfiguration automatisch fort ..."
  resume_packages || {
    rc=$?
    printf '%s\n' "Die Paketkonfiguration ist fehlgeschlagen. Paketname und Fehler stehen oben im Installationsprotokoll." >&2
    return "$rc"
  }
  info "Paketkonfiguration abgeschlossen. Setze die Installation fort ..."
  "${apt_command[@]}" "$@" </dev/null
}

missing=()
command -v curl >/dev/null || missing+=(curl)
command -v jq >/dev/null || missing+=(jq)
if (( ${#missing[@]} )); then
  info "Installiere benötigte Werkzeuge: ${missing[*]}"
  ehive_apt_get update
  apt_install "${missing[@]}"
fi

arch="$(dpkg --print-architecture)"
[[ "$arch" == "$ARCH_REQ" ]] || fail "HiveBus benötigt ${ARCH_REQ}; erkannt wurde ${arch}."

if [[ -n "$TAG" ]]; then
  api="https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
else
  api="https://api.github.com/repos/${REPO}/releases/latest"
fi

info "Ermittle HiveBus-Release aus ${REPO} ..."
release="$(curl -fsSL --retry 3 -H 'Accept: application/vnd.github+json' "$api")" \
  || fail "Das HiveBus-Release konnte nicht geladen werden."
release_tag="$(printf '%s' "$release" | jq -r '.tag_name // empty')"
url="$(printf '%s' "$release" | jq -r --arg arch "$arch" '
  [.assets[]? | select(.name | test("^hivebus_[0-9].*_" + $arch + "\\.deb$"))]
  | .[0].browser_download_url // empty
')"
[[ -n "$release_tag" ]] || fail "Die Release-Antwort enthält keine Version."
[[ -n "$url" ]] || fail "Kein HiveBus-Paket für ${arch} in ${release_tag} gefunden."

tmp_dir="$(mktemp -d -t hivebus-install.XXXXX)"
trap 'rm -rf "$tmp_dir"' EXIT
deb_file="${tmp_dir}/hivebus.deb"

info "Lade HiveBus ${release_tag} ..."
curl -fL --retry 3 --retry-delay 1 -o "$deb_file" "$url"
[[ "$(dpkg-deb -f "$deb_file" Package)" == "$APP_NAME" ]] || fail "Ungültiger Paketname im Release."
[[ "$(dpkg-deb -f "$deb_file" Architecture)" == "$arch" ]] || fail "Falsche Paketarchitektur im Release."
package_version=$(dpkg-deb -f "$deb_file" Version)

package_state() {
  dpkg-query -W -f='${db:Status-Eflag} ${db:Status-Status} ${Version}' "$APP_NAME" 2>/dev/null || :
}

install_release() {
  local log_file state
  local -a result options=(--no-install-recommends)
  if [[ -n "$TAG" ]]; then options+=(--allow-downgrades); fi
  state=$(package_state)
  if [[ $state == "ok installed $package_version" ]]; then
    log_file=$(mktemp "$tmp_dir/apt-output.XXXXX")
    if apt_install --reinstall "${options[@]}" "$deb_file" 2>&1 | tee "$log_file"; then
      return 0
    else
      result=("${PIPESTATUS[@]}")
    fi
    (( result[1] == 0 )) || return "${result[1]}"
    # Another updater can unpack HiveBus while APT waits for the frontend lock.
    (( result[0] == 100 )) && grep -Fq "Internal Error, No file name for $APP_NAME:$arch" "$log_file" || return "${result[0]}"
    state=$(package_state)
    [[ $state == "ok unpacked $package_version" || $state == "ok half-configured $package_version" ]] || return "${result[0]}"
  fi
  if [[ $state == "ok unpacked $package_version" || $state == "ok half-configured $package_version" ]]; then
    info "Schließe die offene HiveBus-Konfiguration ab ..."
  fi
  apt_install "${options[@]}" "$deb_file"
}

info "Installiere HiveBus. Bei belegter Paketverwaltung warte ich bis zu ${lock_timeout} Sekunden."
# _apt needs to traverse this root-owned directory to read the downloaded package.
chmod 0711 "$tmp_dir"
install_release
[[ $(package_state) == "ok installed $package_version" ]] || fail "HiveBus $package_version wurde nicht vollständig eingerichtet."

systemctl enable --now "$UNIT"
for _ in {1..30}; do
  if curl -fsS "http://127.0.0.1:${APP_PORT}/healthz" >/dev/null; then
    ok "HiveBus ${package_version} läuft auf Port ${APP_PORT}."
    exit 0
  fi
  sleep 1
done

systemctl status "$UNIT" --no-pager >&2 || true
fail "HiveBus wurde installiert, der Health-Check ist jedoch fehlgeschlagen."

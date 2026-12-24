#!/bin/bash

# universal | arm64 | x86_64
ARCH="universal"
# github (pinned upstream stable release)
YT_DLP_SOURCE="github"
PARALLEL_DOWNLOADS=5
SKIP_PLUGINS=false

DYLIB_VERSION="1.5.2"
YT_DLP_DOWNLOAD_PATH="https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

printUsageHelp() {
  echo
  echo -e "${BLUE}Usage:${NC}"
  echo -e "    ${GREEN}$0 [-h|--help]:${NC}           Displays this help message"
  echo -e "    ${GREEN}$0 [--arch] <ARCH>:${NC}       Architecture to download dylibs for: universal | arm64 | x86_64"
  echo -e "    ${GREEN}$0 [--yt-dlp-src] <SRC>:${NC}  Pinned yt-dlp source: github"
  echo -e "    ${GREEN}$0 [--parallel] <N>:${NC}      Number of parallel downloads (default: 5)"
  echo -e "    ${GREEN}$0 [--skip-plugins]:${NC}      Skip downloading official plugins"
  echo
}

realpath() (
  OURPWD=$PWD
  cd "$(dirname "$1")" || exit
  LINK=$(readlink "$(basename "$1")")
  while [ "$LINK" ]; do
    cd "$(dirname "$LINK")" || exit
    LINK=$(readlink "$(basename "$1")")
  done
  REALPATH="$PWD/$(basename "$1")"
  cd "$OURPWD" || exit
  echo "$REALPATH"
)

while [[ $# -gt 0 ]]; do
  case "$1" in
  -h | --help)
    printUsageHelp
    exit 0
    ;;
  --arch)
    if [[ -z "$2" || "$2" == -* ]]; then
      echo -e "${RED}You need to specify an architecture when using --arch${NC}" >&2
      printUsageHelp
      exit 1
    fi
    ARCH=$2
    shift 2
    ;;
  --arch=*)
    ARCH=${1#*=}
    if [[ -z "$ARCH" ]]; then
      echo -e "${RED}You need to specify an architecture when using --arch${NC}" >&2
      printUsageHelp
      exit 1
    fi
    shift
    ;;
  --yt-dlp-src)
    if [[ -z "$2" || "$2" == -* ]]; then
      echo -e "${RED}You need to specify a source when using --yt-dlp-src${NC}" >&2
      printUsageHelp
      exit 1
    fi
    YT_DLP_SOURCE=$2
    shift 2
    ;;
  --yt-dlp-src=*)
    YT_DLP_SOURCE=${1#*=}
    if [[ -z "$YT_DLP_SOURCE" ]]; then
      echo -e "${RED}You need to specify a source when using --yt-dlp-src${NC}" >&2
      printUsageHelp
      exit 1
    fi
    shift
    ;;
  --parallel)
    if [[ -z "$2" || "$2" == -* ]]; then
      echo -e "${RED}You need to specify a number of parallel downloads when using --parallel${NC}" >&2
      printUsageHelp
      exit 1
    fi
    PARALLEL_DOWNLOADS=$2
    shift 2
    ;;
  --parallel=*)
    PARALLEL_DOWNLOADS=${1#*=}
    if [[ -z "$PARALLEL_DOWNLOADS" ]]; then
      echo -e "${RED}You need to specify a number of parallel downloads when using --parallel${NC}" >&2
      printUsageHelp
      exit 1
    fi
    shift
    ;;
  --skip-plugins)
    SKIP_PLUGINS=true
    shift
    ;;
  --)
    shift
    break
    ;;
  -*)
    echo -e "${RED}Unknown option: $1${NC}" >&2
    printUsageHelp
    exit 1
    ;;
  *)
    echo -e "${RED}Unexpected argument: $1${NC}" >&2
    printUsageHelp
    exit 1
    ;;
  esac
done
if [[ $# -gt 0 ]]; then
  echo -e "${RED}Unexpected argument: $1${NC}" >&2
  printUsageHelp
  exit 1
fi

case $YT_DLP_SOURCE in
github) ;;
iina)
  echo "The unversioned IINA yt-dlp URL is no longer used; use the pinned GitHub release." >&2
  exit 1
  ;;
*)
  echo -e "${RED}Invalid youtube-dl source: $YT_DLP_SOURCE${NC}"
  printUsageHelp
  exit 1
  ;;
esac

case $ARCH in
universal | arm64 | x86_64)
  DYLIBS_DOWNLOAD_PATH="https://iina.io/dylibs/${DYLIB_VERSION}/${ARCH}"
  ;;
*)
  echo -e "${RED}Invalid architecture: $ARCH${NC}"
  printUsageHelp
  exit 1
  ;;
esac

# Resolve from the checked-out script, not the upstream repository's name.
SCRIPT_PATH=$(realpath "$0") || exit 1
ROOT_PATH=$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd -P) || exit 1

DEPS_PATH="$ROOT_PATH/deps"
LIB_PATH="$DEPS_PATH/lib"
EXEC_PATH="$DEPS_PATH/executable"
PLUGIN_PATH="$DEPS_PATH/plugins"
YT_DLP_PATH="$EXEC_PATH/youtube-dl"

LOCK_PATH="$ROOT_PATH/other/dependency-lock"
LIB_LOCK="$LOCK_PATH/iina-${DYLIB_VERSION}-${ARCH}.sha256"
TOOLS_LOCK="$LOCK_PATH/tools.sha256"

# The lock is a local, version-controlled copy of the official 1.5.2
# dependency set, not an instruction list fetched at build time.
if [[ ! -s "$LIB_LOCK" || ! -s "$TOOLS_LOCK" ]]; then
  echo "Dependency checksum lock missing or empty." >&2
  exit 1
fi
files=()
while read -r digest file extra || [[ -n "$digest$file$extra" ]]; do
  if [[ ! "$digest" =~ ^[a-f0-9]{64}$ || ! "$file" =~ ^[A-Za-z0-9._+-]+\.dylib$ || -n "$extra" ]]; then
    echo "Invalid dependency checksum lock." >&2
    exit 1
  fi
  files+=("$file")
done < "$LIB_LOCK"
if [[ ${#files[@]} -eq 0 ]] || [[ $(printf '%s\n' "${files[@]}" | sort -u | wc -l | tr -d ' ') -ne ${#files[@]} ]]; then
  echo "Dependency checksum lock is empty or contains duplicate filenames." >&2
  exit 1
fi

verify_sha256() {
  local path="$1"
  local expected="$2"
  [[ "$expected" =~ ^[a-f0-9]{64}$ ]] || return 1
  local actual
  actual=$(shasum -a 256 "$path") || return 1
  [[ "${actual%% *}" == "$expected" ]]
}

tool_digest() {
  # Require exactly one well-formed match for this pinned URL.
  awk -v url="$1" '$2 == url { print $1; n++ } END { if (n != 1) exit 1 }' "$TOOLS_LOCK"
}

mkdir -p "$LIB_PATH"

echo -e "${BLUE}Starting downloads in parallel...${NC}"

# Function to download a single file
download_file() {
  local digest="$1"
  local file="$2"
  echo -e "${YELLOW}Downloading ${file}...${NC}"
  local temp
  temp=$(mktemp "$LIB_PATH/.download.XXXXXX") || return 1
  if ! curl -fsS --proto '=https' "${DYLIBS_DOWNLOAD_PATH}/${file}" -o "$temp" || ! verify_sha256 "$temp" "$digest"; then
    echo "Download failed or checksum mismatch: $file" >&2
    rm -f "$temp"
    return 1
  fi
  chmod 644 "$temp" && mv -f "$temp" "${LIB_PATH}/${file}" || { rm -f "$temp"; return 1; }
  echo -e "${GREEN}Downloaded ${file}${NC}"
}

# Export the function so it can be used by xargs
export -f download_file verify_sha256
export DYLIBS_DOWNLOAD_PATH
export LIB_PATH
export YELLOW
export GREEN
export NC

# Process files in smaller batches using xargs
xargs -n 2 -P "$PARALLEL_DOWNLOADS" bash -c 'download_file "$@"' _ < "$LIB_LOCK" || exit 1

mkdir -p "$EXEC_PATH"
echo -e "${YELLOW}Downloading yt-dlp...${NC}"
yt_dlp_temp=$(mktemp "$EXEC_PATH/.download.XXXXXX") || exit 1
yt_digest=$(tool_digest "$YT_DLP_DOWNLOAD_PATH") || { rm -f "$yt_dlp_temp"; exit 1; }
if ! curl -fsSL --proto '=https' --proto-redir '=https' "$YT_DLP_DOWNLOAD_PATH" -o "$yt_dlp_temp" || ! verify_sha256 "$yt_dlp_temp" "$yt_digest"; then
  echo "yt-dlp download failed or checksum mismatch." >&2
  rm -f "$yt_dlp_temp"
  exit 1
fi
chmod 755 "$yt_dlp_temp" && mv -f "$yt_dlp_temp" "$YT_DLP_PATH" || { rm -f "$yt_dlp_temp"; exit 1; }
echo -e "${GREEN}yt-dlp downloaded${NC}"

mkdir -p "$PLUGIN_PATH"

if [[ "$SKIP_PLUGINS" == true ]]; then
  echo -e "${YELLOW}Skipping official plugin downloads.${NC}"
  echo -e "${GREEN}All downloads completed.${NC}"
  exit 0
fi

download_plugin() {
  local asset_url="$1"
  local prefix="$2"
  local asset_name="${asset_url##*/}"
  local digest
  local tmp_path
  digest=$(tool_digest "$asset_url") || return 1
  tmp_path=$(mktemp "$PLUGIN_PATH/.download.XXXXXX") || return 1

  echo -e "${YELLOW}Downloading pinned plugin ${asset_name}...${NC}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' "$asset_url" -o "$tmp_path" || ! verify_sha256 "$tmp_path" "$digest"; then
    echo "Plugin download failed or checksum mismatch: $asset_name" >&2
    rm -f "$tmp_path"
    return 1
  fi

  chmod 644 "$tmp_path" && mv -f "$tmp_path" "$PLUGIN_PATH/$asset_name" || { rm -f "$tmp_path"; return 1; }
  # Only retire an older verified plugin after the replacement has landed.
  find "$PLUGIN_PATH" -maxdepth 1 -type f -name "${prefix}-*.iinaplgz" ! -name "$asset_name" -delete
  echo -e "${GREEN}Downloaded ${asset_name}${NC}"
}

download_plugin "https://github.com/iina/plugin-online-media/releases/download/v0.9.10/iina-plugin-ytdl-0.9.10.iinaplgz" "iina-plugin-ytdl" || exit 1
download_plugin "https://github.com/iina/plugin-userscript/releases/download/v0.9.3/iina-plugin-userscript-0.9.3.iinaplgz" "iina-plugin-userscript" || exit 1
download_plugin "https://github.com/iina/plugin-opensub/releases/download/v0.9.6/iina-plugin-opensub-0.9.6.iinaplgz" "iina-plugin-opensub" || exit 1

echo -e "${GREEN}All downloads completed.${NC}"

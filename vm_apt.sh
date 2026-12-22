#!/usr/bin/env bash
#===============================================================================
#         FILE:  vm_apt.sh
#
#        USAGE:  ./vm_apt.sh
#
#  DESCRIPTION:
#                Exposes APT package status in Prometheus textfile format.
#
#  REQUIREMENTS: bash 4+, apt, apt-cache, apt-mark, apt-get, dpkg, stat
#       AUTHOR:  Philippe LEAL
#      VERSION: 1.6
#      CREATED: 2025-10-02
#===============================================================================

set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# apt/dpkg/rpm output is parsed below: it must not be translated.
export LC_ALL=C

#-------------------------------------------------------------------------------
# Architecture
#-------------------------------------------------------------------------------

arch=$(dpkg --print-architecture 2>/dev/null || echo "unknown")

#-------------------------------------------------------------------------------
# Associative arrays
#-------------------------------------------------------------------------------

declare -A upgrades_pending=()
declare -A upgrades_held=()
declare -A held_lookup=()
declare -A pkg_origin_cache=()

#-------------------------------------------------------------------------------
# Held packages
#-------------------------------------------------------------------------------

while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && held_lookup["$pkg"]=1
done < <(apt-mark showhold 2>/dev/null)

#-------------------------------------------------------------------------------
# Upgradable packages
#-------------------------------------------------------------------------------

upgradable_list=()

while IFS= read -r pkg_name; do
    [[ -z "$pkg_name" ]] && continue

    upgradable_list+=("$pkg_name")

    if [[ -n "${held_lookup[$pkg_name]:-}" ]]; then
        upgrades_held["$pkg_name"]=1
    else
        upgrades_pending["$pkg_name"]=1
    fi
done < <(
    apt list --upgradable 2>/dev/null |
        awk 'NR > 1 {
            sub(/\/.*/, "", $1)
            if ($1 != "") print $1
        }'
)

#-------------------------------------------------------------------------------
# Package origins
#
# Parse the complete apt-cache policy output with one awk process.
#-------------------------------------------------------------------------------

if ((${#upgradable_list[@]} > 0)); then

    policy_output=$(
        apt-cache policy "${upgradable_list[@]}" 2>/dev/null || true
    )

    while IFS=$'\t' read -r pkg origin; do
        [[ -n "$pkg" && -n "$origin" ]] &&
            pkg_origin_cache["$pkg"]="$origin"
    done < <(
        awk -v arch="$arch" '
        # Package header: "bash:"
        /^[^[:space:]]+:$/ {
            pkg=$0
            sub(/:$/, "", pkg)
            candidate=""
            in_candidate=0
            next
        }

        $1 == "Candidate:" {
            candidate=$2
            next
        }

        # Version line, 5 leading characters then the version:
        #  *** 5.2.21-2ubuntu4 500
        #      5.2.21-2ubuntu4 500
        /^ \*\*\* / || /^     [^[:space:]]/ {
            version=($1 == "***" ? $2 : $1)
            in_candidate=(version == candidate)
            next
        }

        # Source line below a version, the first one of the candidate wins:
        #         500 https://repo.example/debian bookworm/main amd64 Packages
        in_candidate && $NF == "Packages" {
            printf "%s\t%s:%s/%s\n", pkg, $2, $3, arch
            in_candidate=0
        }
        ' <<< "$policy_output"
    )
fi

#-------------------------------------------------------------------------------
# Pending upgrades
#-------------------------------------------------------------------------------

echo "# HELP apt_upgrades_pending Apt packages pending updates by origin/arch/package, series only exported when a pending update exists, value is always 1"
echo "# TYPE apt_upgrades_pending gauge"

for pkg_name in "${!upgrades_pending[@]}"; do
    origin="${pkg_origin_cache[$pkg_name]:-unknown}"

    echo "apt_upgrades_pending{origin=\"$origin\",arch=\"$arch\",package=\"$pkg_name\"} 1"
done

#-------------------------------------------------------------------------------
# Held upgrades
#-------------------------------------------------------------------------------

echo "# HELP apt_upgrades_held Apt packages pending updates but held back (apt-mark hold), series only exported when held, value is always 1"
echo "# TYPE apt_upgrades_held gauge"

for pkg_name in "${!upgrades_held[@]}"; do
    origin="${pkg_origin_cache[$pkg_name]:-unknown}"

    echo "apt_upgrades_held{origin=\"$origin\",arch=\"$arch\",package=\"$pkg_name\"} 1"
done

#-------------------------------------------------------------------------------
# Autoremove
#-------------------------------------------------------------------------------

autoremove_count=0

if output=$(apt-get -s autoremove 2>/dev/null); then
    autoremove_count=$(awk '/^Remv / { count++ } END { print count+0 }' <<< "$output")
fi

echo "# HELP apt_autoremove_pending Number of apt packages pending autoremoval (count, 0 = none pending)"
echo "# TYPE apt_autoremove_pending gauge"
echo "apt_autoremove_pending $autoremove_count"

#-------------------------------------------------------------------------------
# APT package cache timestamp
#-------------------------------------------------------------------------------

stamp_file="/var/lib/apt/periodic/update-success-stamp"

if [[ ! -f "$stamp_file" ]]; then
    stamp_file="/var/lib/apt/lists/partial"
fi

ts=0

if [[ -e "$stamp_file" ]]; then
    ts=$(stat -c %Y "$stamp_file" 2>/dev/null || echo 0)
fi

echo "# HELP apt_package_cache_timestamp_seconds Unix timestamp of the last successful apt update run, 0 = unknown/never run"
echo "# TYPE apt_package_cache_timestamp_seconds gauge"
echo "apt_package_cache_timestamp_seconds $ts"

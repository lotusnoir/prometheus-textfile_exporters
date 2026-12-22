#!/usr/bin/env bash
#===============================================================================
#         FILE:  vm_pending_reboot.sh
#
#        USAGE:  ./vm_pending_reboot.sh
#
#  DESCRIPTION: Export reboot requirement status for Prometheus node_exporter.
#               Detects:
#                 - pending reboot
#                 - running kernel
#                 - latest installed kernel
#                 - latest available kernel
#                 - kernel mismatch
#
#  REQUIREMENTS:
#               Debian/Ubuntu:
#                 dpkg-query, dpkg, apt-cache
#
#               RHEL/CentOS/Rocky/Oracle:
#                 rpm, dnf/yum, needs-restarting (optional)
#
#       AUTHOR:  Philippe LEAL (lotus.noir@gmail.com)
#      VERSION: 2.3
#      CREATED: 2025-10-02
#===============================================================================

set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# apt/dpkg/rpm output is parsed below: it must not be translated.
export LC_ALL=C

#-------------------------------------------------------------------------------
# Configuration
#-------------------------------------------------------------------------------

DNF_TIMEOUT="${DNF_TIMEOUT:-30}"

#-------------------------------------------------------------------------------
# Functions
#-------------------------------------------------------------------------------

require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        printf '%s must be run as root!\n' "${0##*/}" >&2
        exit 2
    fi
}

#-------------------------------------------------------------------------------
# Debian / Ubuntu
#-------------------------------------------------------------------------------

# Every value is the full dpkg Version of a kernel image package, revision
# included ("6.1.140-1", "7.0.0-56.56~24.04.1"): on Ubuntu the revision is the
# only part that changes between two kernels.

detect_debian_kernel() {

    local running_release
    local package
    local status
    local version
    local meta
    local images
    local candidate

    running_release=$(uname -r)

    #---------------------------------------------------------------------------
    # Running kernel: version of the package providing it
    #---------------------------------------------------------------------------

    RUNNING_KERNEL=""

    for package in "linux-image-${running_release}" "linux-image-unsigned-${running_release}"; do
        IFS=$'\t' read -r status version < <(
            dpkg-query -W -f='${Status}\t${Version}\n' "$package" 2>/dev/null
        ) || true

        if [[ "${status:-}" == "install ok installed" && -n "${version:-}" ]]; then
            RUNNING_KERNEL="$version"
            break
        fi
    done

    if [[ -z "$RUNNING_KERNEL" ]]; then
        # Fall back to uname -r. Not comparable to the installed/available
        # versions, but avoids leaving RUNNING_KERNEL empty.
        RUNNING_KERNEL="$running_release"
        SCRAPE_ERROR=1
    fi

    #---------------------------------------------------------------------------
    # Latest installed kernel image (removed packages and debug symbols ignored)
    #---------------------------------------------------------------------------

    LATEST_INSTALLED_KERNEL=$(
        dpkg-query -W -f='${Status}\t${Package}\t${Version}\n' 'linux-image-*' 2>/dev/null |
        awk -F'\t' '
            $1 == "install ok installed" &&
            $2 ~ /^linux-image-(unsigned-)?[0-9]/ &&
            $2 !~ /-dbg(sym)?$/ { print $3 }
        ' |
        sort -V |
        tail -n1
    ) || true

    if [[ -z "$LATEST_INSTALLED_KERNEL" ]]; then
        LATEST_INSTALLED_KERNEL="unknown"
        SCRAPE_ERROR=1
    fi

    #---------------------------------------------------------------------------
    # Latest available kernel
    #
    # The installed meta package (linux-image-amd64, linux-image-generic,
    # linux-image-generic-hwe-24.04...) decides which kernel gets installed.
    # Its own version may use another format ("5.15.0.122.122"), so follow its
    # dependency to the real image package and use that candidate version.
    #---------------------------------------------------------------------------

    LATEST_AVAILABLE_KERNEL=$(
        dpkg-query -W -f='${Status}\t${Package}\n' 'linux-image-*' 2>/dev/null |
        awk -F'\t' '
            $1 == "install ok installed" &&
            $2 !~ /^linux-image-(unsigned-)?[0-9]/ { print $2 }
        ' |
        while IFS= read -r meta; do
            images=$(
                apt-cache show --no-all-versions "$meta" 2>/dev/null |
                grep -E '^Depends:' |
                grep -oE 'linux-image-(unsigned-)?[0-9][^ ,|]*'
            ) || true

            for package in $images; do
                candidate=$(
                    apt-cache policy "$package" 2>/dev/null |
                    awk '$1 == "Candidate:" { print $2 }'
                ) || true
                [[ -z "$candidate" || "$candidate" == "(none)" ]] || printf '%s\n' "$candidate"
            done
        done |
        sort -V |
        tail -n1
    ) || true

    if [[ -z "$LATEST_AVAILABLE_KERNEL" ]]; then
        LATEST_AVAILABLE_KERNEL="unknown"
        SCRAPE_ERROR=1
    fi
}

#-------------------------------------------------------------------------------
# RPM based systems
#-------------------------------------------------------------------------------

detect_rpm_kernel() {

    local running_release
    local latest_installed
    local latest_available

    running_release=$(uname -r)

    #---------------------------------------------------------------------------
    # Running kernel
    #
    # Keep the release exactly as reported by uname, but remove the distribution
    # suffix to make comparison with the installed/available kernel consistent.
    #---------------------------------------------------------------------------

    RUNNING_KERNEL="$running_release"
    RUNNING_KERNEL="${RUNNING_KERNEL%%.el[0-9]*}"
    RUNNING_KERNEL="${RUNNING_KERNEL%%.el[0-9]*.*}"

    #---------------------------------------------------------------------------
    # Latest installed kernel
    #
    # rpm -q --last is already sorted by installation date.
    # We only need the first kernel package.
    #---------------------------------------------------------------------------

    latest_installed=$(
        # grep drops the "package kernel is not installed" message.
        rpm -q --last kernel 2>/dev/null |
        grep -m1 '^kernel-[0-9]'
    ) || true

    if [[ -n "$latest_installed" ]]; then

        # First field is:
        # kernel-6.12.0-211.51.1.el10_0.x86_64
        latest_installed="${latest_installed%% *}"

        # Remove kernel-
        latest_installed="${latest_installed#kernel-}"

        # Remove architecture
        latest_installed="${latest_installed%.*}"

        # Remove EL suffix
        latest_installed="${latest_installed%%.el[0-9]*}"

        LATEST_INSTALLED_KERNEL="$latest_installed"

    else

        LATEST_INSTALLED_KERNEL="unknown"
        SCRAPE_ERROR=1

    fi

    #---------------------------------------------------------------------------
    # Latest available kernel
    #
    # dnf list available is the expensive operation.
    # Use repoquery when available because it avoids formatting the complete
    # package list.
    #---------------------------------------------------------------------------

    latest_available=""

    if command -v dnf >/dev/null 2>&1; then

        if command -v dnf5 >/dev/null 2>&1; then

            latest_available=$(
                timeout "$DNF_TIMEOUT" \
                    dnf5 repoquery \
                    --available \
                    --latest-limit=1 \
                    --qf '%{version}-%{release}' \
                    kernel 2>/dev/null |
                head -n1
            ) || true

        else

            latest_available=$(
                timeout "$DNF_TIMEOUT" \
                    dnf repoquery \
                    --available \
                    --latest-limit=1 \
                    --qf '%{version}-%{release}' \
                    kernel 2>/dev/null |
                head -n1
            ) || true

        fi

    elif command -v yum >/dev/null 2>&1; then

        latest_available=$(
            timeout "$DNF_TIMEOUT" \
                yum --quiet list available kernel 2>/dev/null |
            awk '
                /^kernel\./ {
                    print $2
                    exit
                }
            '
        ) || true

    fi

    if [[ -n "$latest_available" ]]; then

        # Remove architecture if repoquery returned it.
        latest_available="${latest_available%%.*.x86_64}"
        latest_available="${latest_available%%.el[0-9]*}"

        LATEST_AVAILABLE_KERNEL="$latest_available"

    else

        # If repositories cannot be queried, use the installed kernel.
        # This avoids reporting an artificial mismatch.
        LATEST_AVAILABLE_KERNEL="$LATEST_INSTALLED_KERNEL"

    fi
}

#-------------------------------------------------------------------------------
# Detect reboot requirement
#-------------------------------------------------------------------------------

detect_reboot_required() {

    # Debian / Ubuntu
    if [[ -f /var/run/reboot-required ]]; then
        REBOOT=1
        REASON="needs_restarting"
    fi

    # RHEL / CentOS / Rocky / Oracle
    if [[ -x /bin/needs-restarting ]]; then

        if /bin/needs-restarting -r >/dev/null 2>&1; then
            :
        else
            needs_restarting_rc=$?

            # needs-restarting -r returns non-zero when a reboot is required.
            # A normal reboot-required result is not a scrape error.
            if [[ "$needs_restarting_rc" -eq 1 ]]; then
                REBOOT=1
                REASON="needs_restarting"
            else
                SCRAPE_ERROR=1
            fi
        fi
    fi
}

#-------------------------------------------------------------------------------
# Main
#-------------------------------------------------------------------------------

require_root

REBOOT=0
KERNEL_MISMATCH="false"
REASON="none"
SCRAPE_ERROR=0

RUNNING_KERNEL="unknown"
LATEST_INSTALLED_KERNEL="unknown"
LATEST_AVAILABLE_KERNEL="unknown"

#-------------------------------------------------------------------------------
# Detect distribution
#-------------------------------------------------------------------------------

if command -v dpkg-query >/dev/null 2>&1; then

    detect_debian_kernel

elif command -v rpm >/dev/null 2>&1; then

    detect_rpm_kernel

else

    SCRAPE_ERROR=1

fi

#-------------------------------------------------------------------------------
# Detect reboot requirement
#-------------------------------------------------------------------------------

detect_reboot_required

#-------------------------------------------------------------------------------
# Kernel mismatch
#-------------------------------------------------------------------------------

if [[ "$LATEST_AVAILABLE_KERNEL" != "unknown" &&
      "$RUNNING_KERNEL" != "unknown" &&
      "$RUNNING_KERNEL" != "$LATEST_AVAILABLE_KERNEL" ]]
then
    KERNEL_MISMATCH="true"
fi

if [[ "$LATEST_INSTALLED_KERNEL" != "unknown" &&
      "$RUNNING_KERNEL" != "unknown" &&
      "$RUNNING_KERNEL" != "$LATEST_INSTALLED_KERNEL" ]]
then
    KERNEL_MISMATCH="true"
fi

# If a reboot is already required and the kernel is different,
# expose the more precise reason.
if [[ "$KERNEL_MISMATCH" == "true" &&
      "$REASON" == "needs_restarting" ]]
then
    REASON="kernel_mismatch"
fi

#-------------------------------------------------------------------------------
# Metric values
#-------------------------------------------------------------------------------

if [[ "$KERNEL_MISMATCH" == "true" ]]; then
    MISMATCH_VALUE=1
else
    MISMATCH_VALUE=0
fi

#---------------------------------------------------------------------------
# node_kernel_installed:
#   1 = a newer kernel package is available in the repo but not yet
#       installed on disk (needs "apt/dnf upgrade")
#   0 = latest kernel package is already installed
#---------------------------------------------------------------------------

INSTALLED_VALUE=0

if [[ "$LATEST_INSTALLED_KERNEL" != "unknown" &&
      "$LATEST_AVAILABLE_KERNEL" != "unknown" &&
      "$LATEST_AVAILABLE_KERNEL" != "$LATEST_INSTALLED_KERNEL" ]]
then
    INSTALLED_VALUE=1
fi

#---------------------------------------------------------------------------
# node_kernel_expected:
#   1 = a kernel package is installed on disk but the system is not yet
#       running it (reboot needed to activate the installed kernel)
#   0 = running kernel matches the latest installed kernel package
#---------------------------------------------------------------------------

EXPECTED_VALUE=0

if [[ "$LATEST_INSTALLED_KERNEL" != "unknown" &&
      "$RUNNING_KERNEL" != "unknown" &&
      "$RUNNING_KERNEL" != "$LATEST_INSTALLED_KERNEL" ]]
then
    EXPECTED_VALUE=1
fi

#-------------------------------------------------------------------------------
# Prometheus metrics
#-------------------------------------------------------------------------------

printf '%s\n' \
    '# HELP vm_pending_reboot Check if a pending reboot is required, 0 = no reboot required, 1 = reboot required' \
    '# TYPE vm_pending_reboot gauge'

printf 'vm_pending_reboot{reason="%s"} %d\n' \
    "$REASON" \
    "$REBOOT"

printf '%s\n' \
    '# HELP vm_pending_reboot_scrape_error Check if an error occurred during detection, 0 = ok, 1 = error' \
    '# TYPE vm_pending_reboot_scrape_error gauge'

printf 'vm_pending_reboot_scrape_error %d\n' \
    "$SCRAPE_ERROR"

printf '%s\n' \
    '# HELP vm_pending_kernel Check if the running kernel differs from the latest installed/available kernel, 0 = running kernel up to date, 1 = kernel mismatch' \
    '# TYPE vm_pending_kernel gauge'

printf 'vm_pending_kernel{running_kernel="%s",latest_installed_kernel="%s",latest_available_kernel="%s"} %d\n' \
    "$RUNNING_KERNEL" \
    "$LATEST_INSTALLED_KERNEL" \
    "$LATEST_AVAILABLE_KERNEL" \
    "$MISMATCH_VALUE"

printf '%s\n' \
    '# HELP node_kernel_expected Check if an installed kernel package is not yet running, 0 = running kernel matches latest installed kernel, 1 = installed kernel not running (reboot needed)' \
    '# TYPE node_kernel_expected gauge'

printf 'node_kernel_expected{running_kernel="%s",latest_installed_kernel="%s"} %d\n' \
    "$RUNNING_KERNEL" \
    "$LATEST_INSTALLED_KERNEL" \
    "$EXPECTED_VALUE"

printf '%s\n' \
    '# HELP node_kernel_installed Check if a newer kernel package is available but not yet installed, 0 = latest kernel package installed, 1 = newer kernel package available but not installed' \
    '# TYPE node_kernel_installed gauge'

printf 'node_kernel_installed{latest_installed_kernel="%s",latest_available_kernel="%s"} %d\n' \
    "$LATEST_INSTALLED_KERNEL" \
    "$LATEST_AVAILABLE_KERNEL" \
    "$INSTALLED_VALUE"

exit 0

# Shared helpers for the build scripts. Sourced, not executed.
#
# shellcheck shell=bash

# git_clone_if_missing <url> <branch> <target>
#
# Clone <url> at <branch> into <target> unless <target> is already a clone.
# A REUSED clone must match the requested revision: tool checkouts are
# pinned by branch, and a stale or wrong-branch reuse would silently bake
# the wrong tool into the device images.
git_clone_if_missing() {
    local url="$1"
    local branch="$2"
    local target="$3"

    if [ -d "${target}/.git" ]; then
        local head_branch head_sha
        head_branch="$(git -C "${target}" symbolic-ref -q --short HEAD 2>/dev/null || true)"
        head_sha="$(git -C "${target}" rev-parse -q --verify HEAD 2>/dev/null || true)"
        if [ -z "${head_sha}" ]; then
            echo "Existing clone at ${target} has no valid HEAD; remove it and re-run" >&2
            return 1
        fi
        if [ "${head_branch}" != "${branch}" ]; then
            echo "Existing clone at ${target} is on '${head_branch:-detached}', expected branch '${branch}'; remove it and re-run" >&2
            return 1
        fi
        echo "Reusing existing clone of ${url} (${branch} @ ${head_sha})"
        return 0
    fi

    git clone --depth 1 --branch "${branch}" "${url}" "${target}"
}

# require_files <file>...
#
# Every listed file must exist. A release missing ANY expected artifact
# must fail the build with the missing filename(s) - silently shipping a
# partial artifact set leads to partial-image flashes on the device.
require_files() {
    local missing=()
    local f
    for f in "$@"; do
        [ -f "${f}" ] || missing+=("${f}")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Missing expected release artifacts:" >&2
        printf '  %s\n' "${missing[@]}" >&2
        return 1
    fi
}

# stage_variant_overlays <repo_root> <port_tree> <variant>
#
# Apply variant-specific overlay staging into an already-extracted
# port_tree (common overlay + ramdisk-overlay from repo_root):
#   normal - common overlay only; no initrd debug marker.
#   debug  - merge overlay-debug/ on top; add /husky-debug-initrd marker
#            into ramdisk-overlay so initrd forensics/panic stay debug-only.
# Always re-assert executable bits on systemd-sleep hooks and the ramdisk
# init script AFTER any debug merge: Windows git checkouts (core.fileMode=false)
# can lose +x in staged files, and systemd-sleep skips non-executable hooks.
stage_variant_overlays() {
    local repo_root="$1"
    local port_tree="$2"
    local variant="$3"

    case "${variant}" in
        normal)
            rm -f "${port_tree}/ramdisk-overlay/husky-debug-initrd"
            ;;
        debug)
            if [ -d "${repo_root}/overlay-debug" ]; then
                mkdir -p "${port_tree}/overlay"
                cp -a "${repo_root}/overlay-debug/." "${port_tree}/overlay/"
            fi
            mkdir -p "${port_tree}/ramdisk-overlay"
            : > "${port_tree}/ramdisk-overlay/husky-debug-initrd"
            ;;
        *)
            echo "Unknown HUSKY_BUILD_VARIANT '${variant}'" >&2
            return 64
            ;;
    esac

    local hook
    if [ -d "${port_tree}/overlay/system/lib/systemd/system-sleep" ]; then
        for hook in "${port_tree}/overlay/system/lib/systemd/system-sleep/"*; do
            if [ -f "${hook}" ]; then
                chmod 0755 "${hook}"
            fi
        done
    fi
    if [ -f "${port_tree}/ramdisk-overlay/scripts/halium" ]; then
        chmod 0755 "${port_tree}/ramdisk-overlay/scripts/halium"
    fi
}

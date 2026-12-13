#!/usr/bin/env bash

set -o nounset            # Fail on use of unset variable.
set -o errexit            # Exit on command failure.
set -o pipefail           # Exit on failure of any command in a pipeline.
set -o errtrace           # Trap errors in functions and subshells.
shopt -s inherit_errexit  # Inherit the errexit option status in subshells.

# Print a useful trace when an error occurs
trap 'echo Error when executing ${BASH_COMMAND} at line ${LINENO}! >&2' ERR

# Create a persisted file in persistent storage if it doesn't exist yet,
# so that it can be bind mounted: a bind mount needs an existing source,
# and systemd would create a missing one as a directory.

# Get inputs from command line arguments
if [[ $# != 6 ]]; then
    printf "Error: 'create-file.bash' requires *six* args.\n" >&2
    exit 1
fi
sourceBase="$1"
target="$2"
user="$3"
group="$4"
debug="$5"
volatile="$6"

if (( debug )); then
    set -o xtrace
fi

source="$sourceBase$target"
if [[ ! -e $source ]]; then
    # As for directories: on persistent storage a missing file may mean
    # lost data, while volatile storage starts out empty on every boot.
    (( volatile )) || printf "Warning: Source file '%s' does not exist; it will be created for you, owned by '%s:%s' with mode '0644'.\n" "$source" "$user" "$group"
    if [[ $target == /etc/machine-id ]]; then
        # An empty machine-id is not a valid one, while "uninitialized"
        # makes systemd treat the boot as the first and generate an ID,
        # which systemd-machine-id-commit then writes through the mount.
        # See https://github.com/nix-community/impermanence/pull/242
        printf 'uninitialized\n' > "$source"
    else
        : > "$source"
    fi
    chown "$user:$group" "$source"
    # What a program creating the file itself usually ends up with
    # (0666 under the common umask 022); programs that need stricter
    # permissions set them on files they find, as they would on files
    # restored from a backup.
    chmod 0644 "$source"
fi

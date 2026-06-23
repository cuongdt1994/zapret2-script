#!/usr/bin/env bash
set -euo pipefail

# Apply immediately (no reboot needed)
sysctl -w vm.overcommit_memory=1

# Persist across reboots
if grep -q '^vm.overcommit_memory' /etc/sysctl.conf; then
    sed -i 's/^vm.overcommit_memory.*/vm.overcommit_memory = 1/' /etc/sysctl.conf
else
    echo 'vm.overcommit_memory = 1' >> /etc/sysctl.conf
fi

echo "Done: $(sysctl vm.overcommit_memory)"

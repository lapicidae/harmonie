#!/bin/bash
#
# Prints the Harmonie welcome banner.

harmonie_version=$(cat /opt/harmonie/version 2>/dev/null || printf '')

printf '\e[1;31m'
printf '______                                       _____  %s\n' "${harmonie_version}"
cat << 'EOF'
___  /_______ ______________ ___________________(_)____
__  __ \  __ `/_  ___/_  __ `__ \  __ \_  __ \_  /_  _ \
_  / / / /_/ /_  /   _  / / / / / /_/ /  / / /  / /  __/
/_/ /_/\__,_/ /_/    /_/ /_/ /_/\____//_/ /_//_/  \___/
EOF
printf '\e[0;33m'
printf '\t\t\t\tpowered by TensorFlow\n\n'
printf '\e[0m'

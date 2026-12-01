#!/bin/zsh
# 還原 backup-local-state.sh 產生的備份。參數與範例見 docs/migration.md。
exec /usr/bin/python3 -IB "${0:A:h}/restore-local-state.py" "$@"

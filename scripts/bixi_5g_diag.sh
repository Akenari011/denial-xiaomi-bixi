#!/bin/sh
echo '=== dmailctl status ==='
dmailctl status 2>&1 || true
echo '=== dmail journal tail ==='
journalctl -u dmail -b 0 --no-pager 2>&1 | tail -n 35 || true

#!/usr/bin/env bash

exec systemd-ask-password --timeout=60 -- "$@" </dev/tty

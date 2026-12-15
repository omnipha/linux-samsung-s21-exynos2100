#!/bin/sh
# Deliberate shellcheck -S error negative control for #173 (unclosed if).
if true; then echo negctrl

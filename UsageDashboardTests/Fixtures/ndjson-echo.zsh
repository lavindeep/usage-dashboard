#!/bin/zsh
IFS= read -r first
IFS= read -r second
print -r -- "$second"
print -r -- "$first"

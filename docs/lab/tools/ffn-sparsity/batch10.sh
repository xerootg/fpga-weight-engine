#!/bin/bash
# Batch 10: push the agent prompts until generation breaks.
cd ~/lab/ffn-sparsity
C="oracle:0.25;oracle:0.15;oracle:0.4:all:0.7:0.7;oracle:0.3:all:0.6:0.6"
CTX=4096 ./run.sh E_tool.txt g10_tool "$C" FS_GEN=160 FS_MAXTOK=8192
CTX=4096 ./run.sh B_edit.txt g10_edit "$C" FS_GEN=160 FS_MAXTOK=8192

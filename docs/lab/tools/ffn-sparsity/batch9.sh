#!/bin/bash
# Batch 9: free greedy generation on the owner's agent prompts (tool call turn, file edit) with sparsity active
# during decode only: does the output stay identical to the dense run, and does tool-call JSON survive?
cd ~/lab/ffn-sparsity
C="oracle:0.75;oracle:0.5;oracle:0.35;up:0.75;up:0.5;none:1:all:0.75;oracle:0.5:all:0.75:0.75"
CTX=4096 ./run.sh E_tool.txt g_tool "$C" FS_GEN=160 FS_MAXTOK=8192
CTX=4096 ./run.sh B_edit.txt g_edit "$C" FS_GEN=160 FS_MAXTOK=8192

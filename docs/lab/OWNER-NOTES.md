# Owner notes for the lab (read before benchmarking)

- The model is for **code authoring and tool calls** (agent use). Benchmarks must reflect that:
  - prompts: writing new code, editing/refactoring a pasted file, and tool-call turns (a system prompt with tool
    schemas, the model emitting JSON tool calls, tool results fed back, multi-turn);
  - check that tool-call JSON stays valid and identical to the no-speculation run at temperature 0;
  - long, repeated system prompts are normal for agents, so prefix reuse and prompt processing matter too;
  - quality matters more than speed: report any quality cost (KLD, top-1 agreement, broken JSON) next to tok/s.

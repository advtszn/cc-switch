---
name: switch
description: Switch Claude Code to another saved account (for example when one runs out of usage) and resume this session there. With no argument, opens an account picker. Also "save NAME", "list" and "rm NAME".
argument-hint: "[NAME | save NAME | list | rm NAME]"
disable-model-invocation: true
allowed-tools: Bash(bash *cc-switch.sh*)
---
!`bash "${CLAUDE_SKILL_DIR}/cc-switch.sh" skill "${CLAUDE_SESSION_ID}" $ARGUMENTS 2>&1`

The output above is from cc-switch. Repeat it to the user exactly, in a code block, and do nothing else.

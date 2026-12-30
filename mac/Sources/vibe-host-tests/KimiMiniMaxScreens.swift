// Real screens of Kimi Code 2.11.0 and MiniMax Code 0.9.2 (captured 2026-12-27 at 46 and 100 columns), paths replaced.
enum KimiMiniMaxScreens {
    static let kimiApproval = #"""

       Running commands

     ──────────────────────────────────────────────────────────────────────────────────────────────────
       ▶ Run this command?

       cwd: /Users/dev/proj
       $ touch made-by-fake.txt && ls
         Create a file

       ▶ 1. Approve once
         2. Approve for this session
         3. Reject
         4. Reject with feedback

       ↑/↓ select · 1/2/3/4 choose · ↵ confirm
     ──────────────────────────────────────────────────────────────────────────────────────────────────
    """#
    static let kimiApprovalNarrow = #"""
     ❯ KT:bash

     ● 我来处理。

       Running commands

     ────────────────────────────────────────────
       ▶ Run this command?

       cwd: /Users/dev/pro...
       $ touch made-by-fake.txt && ls
         Create a file

       ▶ 1. Approve once
         2. Approve for this session
         3. Reject
         4. Reject with feedback

       ↑/↓ select · 1/2/3/4 choose · ↵ confirm
     ────────────────────────────────────────────
    """#
    static let kimiQuestion = #"""
     ────────────────────────────────────────────
      question

       颜色    Submit

      ? 用哪种颜色？

       → [1] 红色
             暖
         [2] 蓝色
             冷
         [3] Other




       ↑↓ select  1-3 / ↵ choose  ←/→/tab swit...
     ────────────────────────────────────────────
    """#
    static let kimiReview = #"""
     ────────────────────────────────────────────
      question

      (✓) 颜色   Submit

      Review your answer before submit

       Q  用哪种颜色？
       →  蓝色

      Ready to submit your answers?

       → [1] Submit
         [2] Cancel


       ↑↓ select  1/2 choose  ↵ confirm  ←/→/t...
     ────────────────────────────────────────────
    """#
    static let kimiTrust = #"""
     ────────────────────────────────────────────
      Trust this project?
      ↑↓ navigate · Enter select · Esc exit

      /Users/dev/scra
      tchpad/fake/proj3

      No project integrations or instructions to
      activate.

      Trust is remembered for this project,
      including future project config changes.
      Tool approvals follow your permission
      settings.

       ❯ Trust and continue
         Exit
     ────────────────────────────────────────────
    """#
    static let kimiIdle = #"""

     ● 收到，这是假模型的回答。

      Worked for 7s · done 2:20 AM
     ╭──────────────────────────────────────────╮
     │ >                                        │
     ╰──────────────────────────────────────────╯
     fake-1  …/scratchpad/fake/proj  main [±]
                          context: 1% (1.2k/125k)
    """#
    static let minimaxApproval = #"""

      ● 我来处理。

      └ • Running code · Run a command
        └ … Running Run python


      ╭─ ◆ Approval required ───────────────────────────────────────────────────────────────── Bash ─╮
      │ Run this command?                                                                            │
      │                                                                                              │
      │   $ python3 -c "print(1)" && chmod 600 hello.txt                                             │
      │   PTC: Run a command                                                                         │
      │   Why · From PTC: Needs confirmation: bash subcommand decision for "python3 -c "print(1)"".  │
      │   Needs confirmation: SOFT interpreter-inline: python -c inline code execution               │
      │                                                                                              │
      │ › 1 Allow for this conversation    Ask again in a new conversation                           │
      │   2 Always allow matching actions  Stop asking for the scope below                           │
      │   3 Deny and guide MCode           Add guidance for MCode                                    │
      │                                                                                              │
      │   Always       - ["python3","-c","print(1)"]                                                 │
      │                - ["chmod","600","hello.txt"]                                                 │
      ├──────────────────────────────────────────────────────────────────────────────────────────────┤
      │ ↑/↓ choose · Enter confirm · Esc deny · Ctrl+C stop                                          │
      ╰──────────────────────────────────────────────────────────────────────────────────────────────╯

      …/scratchpad/fake/proj │ ◇ KT:rm │ ⎇ main │ Ask │ ✦ fake-1 · Thinking On │ Context 99% left
    """#
    static let minimaxApprovalNarrow = #"""

    └ • Running code · Run a command
      └ … Running Run python


    ╭─ ◆ Approval required ─────────────── Bash ─╮
    │ Run this command?                          │
    │                                            │
    │   $ python3 -c "print(1)" && chmod 600     │
    │     hello.txt                              │
    │   PTC: Run a command                       │
    │   Why · From PTC: Needs confirmation: bash │
    │   subcommand decision for "python3 -c      │
    │   "print(1)"". Needs confirmation: SOFT    │
    │ Details 6 of 8 lines · Ctrl+E review all   │
    │                                            │
    │ › 1 Allow for this conversation            │
    │   2 Always allow matching actions          │
    │   3 Deny and guide MCode                   │
    ├────────────────────────────────────────────┤
    │ Enter confirm · Esc deny · Ctrl+C stop     │
    ╰────────────────────────────────────────────╯

    ◇ KT:rm │ ⎇ main │ ASK │ ✦ fake-1 │ Ctx 128K
    """#
    static let minimaxDeny = #"""

      ╭─ × Deny action ─────────────────────────────────────────────────────────────────────── Bash ─╮
      │ Deny this action?                                                                            │
      │                                                                                              │
      │   $ python3 -c "print(1)" && chmod 600 hello.txt                                             │
      │   PTC: Run a command                                                                         │
      │   Why · From PTC: Needs confirmation: bash subcommand decision for "python3 -c "print(1)"".  │
      │   Needs confirmation: SOFT interpreter-inline: python -c inline code execution               │
      │                                                                                              │
      │ Add guidance for MCode, or leave this blank.                                                 │
      │                                                                                              │
      ├──────────────────────────────────────────────────────────────────────────────────────────────┤
      │ Enter deny · Esc go back · Ctrl+C stop                                                       │
      ╰──────────────────────────────────────────────────────────────────────────────────────────────╯

      …/scratchpad/fake/proj │ ◇ KT:rm │ ⎇ main │ Ask │ ✦ fake-1 · Thinking On │ Context 99% left
    """#
    static let minimaxQuestion = #"""

    ● 我来处理。


    ╭─ Ask ───────────────────────────── 1 of 1 ─╮
    │ 颜色                                       │
    │ 用哪种颜色？                               │
    │                                            │
    │ › 1  红色                                  │
    │   2  蓝色                                  │
    │   3  Other…                                │
    ├────────────────────────────────────────────┤
    │ Enter send · Esc cancel                    │
    ╰────────────────────────────────────────────╯

    ◇ KT:ask │ ⎇ main │ ASK │ ✦ fake-1 │ Ctx 99%
    """#
    static let minimaxQuestionWide = #"""

      ● 我来处理。


      ╭─ Ask ─────────────────────────────────────────────────────────────────────────────── 1 of 1 ─╮
      │ 颜色                                                                                         │
      │ 用哪种颜色？                                                                                 │
      │                                                                                              │
      │ › 1  红色                                                                                    │
      │   2  蓝色                                                                                    │
      │   3  Other…                                                                                  │
      ├──────────────────────────────────────────────────────────────────────────────────────────────┤
      │ ↑↓ move · 1-3 select · Enter send · Esc cancel                                               │
      ╰──────────────────────────────────────────────────────────────────────────────────────────────╯

      …/scratchpad/fake/proj │ ◇ KT:bash │ ⎇ main │ Ask │ ✦ fake-1 · Thinking On │ Context 99% left
    """#
    static let minimaxIdle = #"""

    ● 收到，这是假模型的回答。

      └ Completed in 4s · ⚡ 6667 tok/s

      Suggested next message · Tab accept
      ────────────────────────────────────────────
    ›  收到，这是假模型的回答。
      ────────────────────────────────────────────

    ◇ KT:rm │ ⎇ main │ ASK │ ✦ fake-1 │ Ctx 99%
    """#
}

# PathExp v0.05b: Reconstruction Notes

The original source code of Path Expand has been lost. `PathExp.asm` was reconstructed in 2026 from the surviving `PathExp.com` (6773 bytes, version string `v0.05b:0021`) with the help of Claude (Anthropic). Instructions and data match the binary byte for byte. Labels, names and comments are reconstructions, not the author's originals.

## Building

```
tasm pathexp.asm
tlink /t pathexp.obj
```

Assemble with a single pass, **without `/m`**. The reconstruction depends on TASM's single-pass behaviour (see "About the NOPs"). The CPU must be an 80186 or higher: the code uses `PUSHA/POPA`, `PUSH imm` and `SHR reg,4`, so the source starts with `.186`.

How it was verified: the same instruction and data stream was also generated as a NASM listing, assembled, and disassembled again. The result matches `PathExp.com` instruction for instruction and byte for byte in all data. There are only two encoding differences, and both are NASM optimizations: NASM shortens `sub ax,10h` and `add ax,2` to the sign-extended form, while TASM uses the accumulator form found in the binary. The TASM source itself has not yet been run through a real TASM.

## Layout

| Offset | Content |
|---|---|
| `0100h` | `jmp Install` |
| `0103h` | Signature `08h,'PathExp'`, followed by the saved vectors of INT 09h, 21h, 28h |
| `0117h` | Resident code: `Int09Handler`, `Int21Handler`, `Int28Handler`, `ExpandToken`, `BuildCompletion`, `FindMatches`, `Search83`, `SearchLFN`, `DumpMatch`, `ScrollUp`, `GetCursorOffset` |
| `08D2h` | Resident data and buffers |
| `126Eh` | `ResidentEnd`: installer, option parser, messages. Not resident: INT 21h/31h keeps `(126Eh >> 4) + 1 = 127h` paragraphs |

## How it works

### INT 09h (entry `0117h`)
- If the TSR is disabled, the key goes on to the old handler.
- While an injection is running (`InjectActive`), the key is read from port 60h, acknowledged and **dropped**.
- On TAB (make code `0Fh`), the handler stores the cursor position in `TabCursor`. It copies the key macro `TabMacro` (Backspace, Home) into `KeyQueue` and sets `ExpandPending`. The TAB itself is passed on.
- Any other scan code cancels a pending expansion, including the TAB break code `8Fh`.

### INT 28h (DOS idle)
1. Runs only at the top-level shell: `INT 21h/62h` must return a PSP that is its own parent (`PSP:0016h`). This is the v0.05 fix for "crash when a program waits for input". It also means PathExp does nothing in a secondary shell.
2. `IdleDelay` counts idle calls down.
3. While `KeyQueue` has entries, it injects **one** key per call with `INT 16h/05h`. During that time it hides the cursor (CRTC register 0Ah) and locks the keyboard. When the queue is empty, it waits another 1000 idle calls so that DOSKEY can process the keys.
4. Otherwise, if a TAB is pending, it calls `ExpandToken`.

### The key trick
The TAB first reaches DOSKEY, which inserts it. The queued Backspace removes the TAB again, and Home moves the cursor to the start of the input. The cursor position after that (`LineStart`) tells where the prompt ends, regardless of what the prompt looks like (v0.02 fix). `ExpandToken` then queues:

1. one cursor-right (`0FFh,4Dh`) per character, back to the TAB position,
2. one Backspace per character of the token,
3. an opening quote, the path prefix, the match, a closing quote, and a space or backslash, as needed.

DOSKEY processes these keys like normal typing. That is why PathExp needs DOSKEY (checked with `INT 2Fh/4800h`).

### Search
- The token is read backwards from the text screen at `B800h`, two bytes per character. Quotes are counted and spaces end the token outside quotes.
- A token at the start of the line (`ExecOnly`) searches only directories plus `*.bat`, `*.com` and `*.exe`.
- **8.3:** `INT 21h/4Eh/4Fh`. The private DTA is the PSP:0080h of the resident copy, which costs no extra memory.
- **LFN:** `INT 21h/714Eh/714Fh/71A1h`, with the find data at `1126h` and the name at `1152h`.
- With several matches, `FoundName` is cut down to the common prefix: 13 bytes in 8.3 mode, 259 bytes in LFN mode (compared in lower case). A space in the pattern or in a match makes the result quoted.

### Installer
It prints the banner and parses the options into its own copy. It then sends the installation check `AX=4711h, DX=0815h, DS:SI -> Signature`, and a resident copy answers with its segment in AX.
- **Resident copy found:** if no options were given, it reports the status. With options, it parses them a second time, now into the resident copy through ES. With `/U`, it uninstalls, but only if INT 09h, 21h and 28h still point to the resident copy. Otherwise it sets the resident copy's disabled flag.
- **No resident copy:** it checks for DOSKEY, saves the InDOS pointer and the DTA, hooks the three interrupts, frees the environment and tests the LFN API with a search for `*`. Then it terminates and stays resident.

Options can be combined (`/DSP`), and `/u` also uninstalls. An unknown letter is patched into the error message (`UnknownOptChar`).

## Variables

| Offset | Name | Meaning |
|---|---|---|
| `08D2` | `ExpandPending` | TAB seen, expansion requested |
| `08D3` | `IdleBusy` | re-entrancy guard of INT 28h |
| `08D4` | `InjectActive` | injection running: keys dropped, cursor hidden |
| `08D5` | `TSRDisabled` | `/D`, `/d` |
| `08D6` | `IdleDelay` | idle calls to wait |
| `08D8` | `ListMatches` | double-TAB listing, never set to 1 |
| `08D9` | `LastScanCode` | previous scan code |
| `08DA` | `SearchPattern` | token plus wildcards (201h bytes) |
| `0ADB` | `KeyQueue` | keys to inject (401h bytes): ASCII, or `0FFh` followed by a scan code |
| `0EDC` | `QueuePos` | next key to inject |
| `0EDE` | `QueueStart` | queue offset after the cursor-right keys |
| `0EE0` | `TabMacro` | `4, 08h, 0FFh,47h, 0` = Backspace, Home |
| `0EE5` | `CrLf` | `0Dh,0Ah,'$'`, unused |
| `0EE8` | `LineStart` | video offset of the input start |
| `0EEA` | `TabCursor` | video offset of the cursor at TAB time |
| `0EEC` | `LastBackslash` | last backslash in the token |
| `0EEE` | `NameLen` | length of the name part |
| `0EF0` | `TokenLen` | token length without quotes |
| `0EF2` | `CursorPending` | cursor must be shown again |
| `0EF3` | `FoundName` | match / common prefix |
| `0FFD` | `PrevName` | previous match |
| `1107` | `MatchCount` | number of matches (a byte) |
| `1108` | `MatchIsDir` | a directory was found |
| `1109` | `ExecOnly` | executables and directories only |
| `110B` | `CopyPrefix` | re-type the path prefix |
| `110C`, `110D`, `110E` | `OptSpace`, `OptBackslash`, `OptLFN` | options `/S`, `/P`, `/L`, all initially **1** |
| `110F` | `ExtBat`, `ExtCom`, `ExtExe` | `'.bat',0,'com','exe'` |
| `111A` | `DtaSeg:DtaOfs` | private DTA |
| `111E` | `OldDtaSeg:OldDtaOfs` | DTA of the interrupted program |
| `1122` | `InDosSeg:InDosOfs` | InDOS pointer |
| `1126` | `LfnFindData` | LFN find data, name at `1152h` |
| `1264` | `LfnHandle` | LFN search handle |
| `1266` | `SearchAttr` | LFN attributes (`00F7h`, or `10F7h` for directories only) |
| `1268`-`126C` | `InQuote`, `NeedQuotes`, `OpenQuote`, `CloseQuote`, `QuoteCount` | quote handling |
| `1B70`-`1B74` | `ResidentFound`, `CanUninstall` (initially **1**), `OptionsGiven`, `UninstallReq`, `HelpReq` | installer state |

## Bugs and quirks of the original

All of them are kept in the source and commented there.

1. **InDOS check reads the wrong address.** `push cs:[InDosSeg] / pop es / cmp es:[InDosOfs],0` compares the word at DOS segment:`1124h` (the offset of the variable itself) instead of the InDOS flag. A correct "InDOS = 0" check would almost never pass inside INT 28h, so PathExp actually depends on this bug and on that word being 0.
2. **The installation check is a DOS call.** Without a resident copy, `AX=4711h, DX=0815h` is `AH=47h`, "get current directory" of drive U:. If U: exists, DOS writes its current path over the signature, and over the INT 09h entry at `0117h` if the path is 20 characters or longer. If the current directory of U: is the root, the path is empty: `xor ch,ch` sets ZF, and PathExp believes it is already resident. Status, `/D` and `/U` then act on segment `0100h`.
3. **Directories-only search fails in 8.3 mode.** `Search83` always uses `CX=0010h` and ignores `SearchAttr`, so files are returned as well. In addition, a single `7100h` error from the LFN API switches `OptLFN` off until `/L` is given. This is the most likely cause of known issue 1 (Samba).
4. **A typed extension breaks the executables search.** The extension masks are appended to the token, so `PATHEXP.C` becomes `PATHEXP.C*.bat`, `PATHEXP.C*.com` and so on. This is known issue 2.
5. **The match counter is a byte.** 256 matches count as none, and 257 as a unique match.
6. **132-column modes do not work.** `add bl,bl` overflows at 128 columns or more. Only video page 0 at `B800h` is supported.
7. **Modifier keys can get stuck.** During the injection all keys are dropped, including Shift, Ctrl and Alt releases.
8. **The cursor is hidden through the wrong bit.** CRTC register 0Ah, bit 4 is set instead of bit 5. This works on VGA because the cursor start then lies below its end. On EGA the register cannot be read back.
9. **A fast TAB release can cancel the expansion.** The release code `8Fh` cancels a pending expansion unless INT 28h has already started the injection.
10. Smaller items:
    - The LFN test calls `71A1h` even when the search failed, with the error code as the handle.
    - `SearchLFN` writes the terminator one byte too far. This is harmless, because the correct one follows.
    - "Buffer full" from `INT 16h/05h` is ignored.
    - The wait of 1000 idle calls depends on CPU speed.
    - The error message says `int 08h` instead of `int 09h`.

## Unfinished feature: double-TAB listing

After a TAB, the INT 09h handler compares the previous scan code with TAB again, but the branch is empty (`jnz` over three NOPs at `014Ah`). Setting `ListMatches` was evidently commented out. `ListMatches` is only ever cleared. Everything attached to it is dead code: the extra `ScrollUp` calls in `ExpandToken`, `DumpMatch` in both search routines, and the early exit in `BuildCompletion`. `DumpMatch` would not work as written anyway. This looks like a bash-style listing of all matches on a double TAB that was never finished.

## About the NOPs

All 394 NOPs in the binary were produced by TASM in its default single pass: 105 groups of three after conditional jumps, 18 single NOPs after `JMP`, and 61 single NOPs after `mov`/`cmp` instructions.

- `JUMPS` reserves 5 bytes for a forward conditional jump and 3 bytes for a forward `JMP`. If the short form fits, the rest is filled with NOPs: `jcc short` + 3 NOPs, `jmp short` + 1 NOP.
- Conditional jumps that are out of range are expanded into `jNcc $+5 / jmp near`. In the source they are single conditional jumps.
- A forward reference to a variable of unknown type is sized as a word in pass 1. A `mov [ByteVar],imm` (6 bytes as a word, 5 as a byte) and a `cmp [ByteVar],0FFh` therefore each get one NOP. `cmp`, `inc` and `xor` with small immediates have the same size either way and get none. The source therefore writes these operands without `BYTE PTR`. With `BYTE PTR`, the NOPs would disappear.

This pattern explains every NOP in the binary without exception.

## Confidence

- **Certain:** all instructions and data. Verified by reassembling (see "Building").
- **High:** the function of the interrupt handlers, the key macro, the search logic and the bugs listed above.
- **Medium:** the meaning of some flags (`CopyPrefix`, `OpenQuote`, `CloseQuote`) and the exact boundaries between helper routines.
- **Unknown:** the original names, comments, macros and source formatting.

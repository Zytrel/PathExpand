;=============================================================================
; PathExp.asm - Path Expand v0.05b (build 0021)
; DOS TSR that completes file and directory names at the DOSKEY prompt
; when TAB is pressed.
;
; Copyright (c) 1998-2000 by Tobias Melchers
;
; NOTE: The original source code of Path Expand has been lost.
;       This file was reconstructed in 2026 from the surviving PATHEXP.COM
;       with the help of Claude (Anthropic).  Instructions and data match
;       the binary byte for byte; all labels, names and comments are
;       reconstructed and are not the original ones.  Known bugs of the
;       original are kept as they are and only commented (see PathExp.md).
;
; Build (Turbo Assembler, single pass, i.e. WITHOUT /m):
;       tasm pathexp.asm
;       tlink /t pathexp.obj
;
;       The NOPs in PATHEXP.COM are produced by TASM itself:
;       - JUMPS reserves 5 bytes for every forward conditional jump and
;         3 bytes for every forward JMP; short jumps are padded with NOPs.
;       - A forward reference to a byte variable is sized as a word in
;         pass 1; "mov [Var],imm" and "cmp [Var],0FFh" therefore get one
;         NOP.  For this reason such operands are written without
;         BYTE PTR below.
;       - Conditional jumps that are out of range are expanded by JUMPS
;         into "jNcc $+5 / jmp near".
;
; CPU:  80186 or higher (PUSHA/POPA, PUSH imm, SHR reg,imm).
;
; Memory layout (offsets in the PSP segment):
;       0100h  jump to the installer
;       0103h  signature and saved interrupt vectors
;       0117h  resident code: INT 09h, INT 21h, INT 28h handlers + helpers
;       08D2h  resident data and buffers
;       126Eh  ResidentEnd: installer, option parser, messages (discarded)
;=============================================================================

                .MODEL  TINY
                .186
                JUMPS
                LOCALS  @@
                .CODE
                ORG     100h

Start:  jmp     Install                         ; skip the resident part

Signature       db      8,'PathExp'           ; length byte is part of the compared bytes
OldInt09        dd      0
OldInt21        dd      0
OldInt28        dd      0

; -----------------------------------------------------------------------------
; INT 09h - keyboard hardware interrupt
;
; Disabled:            chain to the old handler.
; Injection running:   read and drop the key (also Shift/Ctrl/Alt releases!).
; TAB (make code 0Fh): remember the cursor position and queue the macro
;                      Backspace + Home.  The TAB itself is passed on, so
;                      DOSKEY first inserts it; Backspace removes it again and
;                      Home moves the cursor to the start of the input.  Then
;                      LineStart tells where the prompt ends.
; Any other code:      cancel a pending expansion.  This includes the TAB break
;                      code 8Fh, so INT 28h must start the injection before
;                      TAB is released.
; -----------------------------------------------------------------------------
Int09Handler    PROC    NEAR
        cmp     cs:[TSRDisabled],0
        jnz     @@Chain                         ; disabled
        cmp     cs:[InjectActive],0
        jnz     @@SwallowKey                    ; injection running
        push    ax
        push    cx
        push    dx
        push    si
        push    di
        push    ds
        push    es
        mov     ax,cs
        mov     ds,ax
        mov     es,ax
        cld
        in      al,60h                          ; scan code
        push    ax
        cmp     al,0Fh                          ; TAB make code?
        jnz     @@OtherKey
        cmp     [LastScanCode],0Fh
        jnz     @@NotDoubleTab
        ; mov     [ListMatches],1    ; double TAB: list all matches (never finished)
@@NotDoubleTab:
        cmp     [ExpandPending],1
        jz      @@Done                          ; already pending
        call    GetCursorOffset
        mov     [TabCursor],ax
        mov     si,offset TabMacro
        mov     di,offset KeyQueue
        xor     ch,ch
        mov     cl,[si]
        inc     si
        rep movsb                               ; KeyQueue = Backspace, Home
        mov     [ExpandPending],1
        jmp     @@Done
@@OtherKey:
        mov     [ExpandPending],0
        mov     [KeyQueue],0
        mov     [ListMatches],0
@@Done:
        pop     ax
        mov     [LastScanCode],al
        pop     es
        pop     ds
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     ax
@@Chain:
        jmp     cs:[OldInt09]
@@SwallowKey:
        push    ax                              ; drop the key
        in      al,60h
        mov     al,20h
        out     20h,al                          ; EOI
        pop     ax
        iret
Int09Handler    ENDP

; -----------------------------------------------------------------------------
; INT 21h - installation check
;
; In:  AX = 4711h, DX = 0815h, DS:SI -> Signature
; Out: AX = segment of the resident copy
;
; Without a resident copy DOS gets this call as AH=47h "get current
; directory" for drive DL=15h (U:).  If U: exists, DOS writes the path to
; DS:SI, i.e. over Signature (see Install).
; -----------------------------------------------------------------------------
Int21Handler    PROC    NEAR
        cmp     ax,4711h
        jnz     @@Chain
        cmp     dx,0815h
        jnz     @@Chain
        push    cx
        push    si
        push    di
        push    es
        cld
        push    cs
        pop     es
        mov     di,offset Signature
        xor     ch,ch
        mov     cl,[di]
        repe cmpsb                              ; compares 8 bytes incl. the length byte
        pop     es
        pop     di
        pop     si
        pop     cx
        jnz     @@Chain
        push    cs
        pop     ax                              ; AX = resident segment
        iret
@@Chain:
        jmp     cs:[OldInt21]
Int21Handler    ENDP

; -----------------------------------------------------------------------------
; INT 28h - DOS idle interrupt, does the real work
;
; 1. Only at the top level shell (current PSP is its own parent) and
;    after IdleDelay has run down.
; 2. If KeyQueue holds keys, inject ONE key per call via INT 16h/05h,
;    with the keyboard locked and the cursor hidden.  When the queue is
;    empty, wait 1000 more idle calls (3E8h) so DOSKEY can process them.
; 3. Otherwise, if a TAB is pending, run ExpandToken, which fills KeyQueue
;    with the keys that rewrite the token.
; -----------------------------------------------------------------------------
Int28Handler    PROC    NEAR
        pusha
        push    ds
        push    es
        ; BUG: this reads the word at DOS segment:1124h (the offset of the
        ; variable InDosOfs itself) instead of the InDOS flag at InDosSeg:InDosOfs.
        ; A correct "InDOS = 0" check would almost never pass inside INT 28h,
        ; where InDOS is usually 1, so PathExp only works because of this bug.
        push    cs:[InDosSeg]
        pop     es
        cmp     es:[InDosOfs],0
        jnz     @@Chain
        ; Only at the top level shell: PSP:0016h (parent PSP) = own PSP
        push    ax
        push    bx
        mov     ah,62h                          ; get PSP
        int     21h
        push    bx
        pop     ds
        cmp     bx,word ptr ds:[16h]
        pop     bx
        pop     ax
        jnz     @@Chain
        mov     ax,cs
        mov     ds,ax
        mov     es,ax
        cld
        cmp     [IdleDelay],0                   ; wait?
        jz      @@DelayOver
        dec     [IdleDelay]
        jmp     @@Chain
@@DelayOver:
        cmp     [IdleBusy],0
        jnz     @@Chain
        mov     [IdleBusy],1
        cmp     [KeyQueue],0                    ; keys to inject?
        jz      @@NoQueue
        mov     [InjectActive],1
        ; Hide the cursor: CRTC register 0Ah, bit 4 (the disable bit would be 5)
        mov     al,0Ah
        mov     dx,03D4h
        out     dx,al
        inc     dx
        in      al,dx
        or      al,10h
        out     dx,al
        mov     si,[QueuePos]
        cmp     [si+KeyQueue],0
        jz      @@QueueEmpty
        xor     cx,cx
        cmp     [si+KeyQueue],0FFh              ; 0FFh = scan code follows
        jz      @@ExtendedKey
        mov     cl,[si+KeyQueue]
        jmp     @@PutKey
@@ExtendedKey:
        inc     si
        mov     ch,[si+KeyQueue]
@@PutKey:
        mov     ah,05h
        int     16h                             ; BIOS: store key in buffer
        inc     si
        mov     [QueuePos],si
        jmp     @@InjectDone
@@QueueEmpty:
        mov     [QueuePos],0
        mov     [KeyQueue],0
        mov     [IdleDelay],03E8h               ; 1000 idle calls
@@InjectDone:
        jmp     @@Unbusy
@@NoQueue:
        cmp     [CursorPending],1
        jnz     @@CheckPending
        mov     [InjectActive],0
        mov     [CursorPending],0
        mov     al,0Ah
        mov     dx,03D4h
        out     dx,al
        inc     dx
        in      al,dx
        and     al,0EFh
        out     dx,al
@@CheckPending:
        cmp     [ExpandPending],1
        jnz     @@Unbusy
        mov     [ExpandPending],0
        call    ExpandToken                     ; expand the token
        mov     [CursorPending],1
@@Unbusy:
        mov     [IdleBusy],0
@@Chain:
        pop     es
        pop     ds
        popa
        jmp     cs:[OldInt28]
Int28Handler    ENDP

; -----------------------------------------------------------------------------
; ExpandToken - read the token left of the TAB position from the screen
;
; At this point Backspace and Home have been processed, so the cursor is at
; the start of the input (LineStart).  KeyQueue gets one cursor-right key
; (0FFh,4Dh) per character up to the TAB position.  The token is then
; scanned backwards from TabCursor on the text screen at B800h (two bytes
; per character), quotes are counted and the token is copied, without
; quotes, to SearchPattern.
; -----------------------------------------------------------------------------
ExpandToken     PROC    NEAR
        push    es
        call    GetCursorOffset
        mov     [LineStart],ax
        push    es
        push    40h
        pop     es
        mov     si,4Ah                          ; BIOS: number of columns
        mov     bx,es:[si]
        mov     si,84h                          ; BIOS: number of rows - 1
        mov     al,es:[si]
        pop     es
        ; If TAB was hit in the last 8 columns of the last line the screen has
        ; scrolled up one line: correct TabCursor by one line
        inc     al
        add     bl,bl
        mul     bl
        sub     ax,10h
        cmp     [TabCursor],ax
        jc      @@NoScroll
        sub     [TabCursor],bx
@@NoScroll:
        mov     ax,[TabCursor]
        sub     ax,[LineStart]
        xor     si,si
@@ArrowLoop:
        cmp     si,ax
        jnc     @@ArrowsDone
        mov     [si+KeyQueue],0FFh              ; cursor right
        inc     si
        mov     [si+KeyQueue],4Dh
        inc     si
        jmp     @@ArrowLoop
@@ArrowsDone:
        mov     [QueueStart],si
        mov     [si+KeyQueue],0
        push    0B800h
        pop     es
        mov     si,[TabCursor]
        ; Abort unless the cursor is at the end of a token
        cmp     byte ptr es:[si],21h
        jnc     @@Abort
        cmp     byte ptr es:[si-2],21h          ; char left of the cursor must be printable
        jc      @@Abort
        mov     [ExecOnly],0
        mov     [InQuote],0
        mov     [QuoteCount],0
@@ScanBack:
        sub     si,2
        cmp     byte ptr es:[si],'"'            ; quote?
        jnz     @@NotQuote
        xor     [InQuote],1
        inc     [QuoteCount]
        cmp     [QuoteCount],2
        jnc     @@FoundStart
@@NotQuote:
        cmp     [InQuote],1
        jz      @@KeepScanning
        cmp     byte ptr es:[si],21h            ; space ends the token outside quotes
        jc      @@FoundStart
@@KeepScanning:
        cmp     si,[LineStart]
        jnc     @@ScanBack
        mov     [ExecOnly],1
@@FoundStart:
        cmp     si,[LineStart]
        ja      @@CopyToken
        mov     [ExecOnly],1
@@CopyToken:
        add     si,2
        xor     di,di
        mov     [LastBackslash],0
@@CopyLoop:
        cmp     si,[TabCursor]
        jnc     @@CopyDone
        mov     ah,es:[si]
        cmp     ah,'\'                          ; backslash?
        jnz     @@NotBackslash
        mov     [LastBackslash],di
@@NotBackslash:
        cmp     ah,'"'
        jz      @@NextChar
        mov     [di+SearchPattern],ah
        inc     di
@@NextChar:
        add     si,2
        jmp     @@CopyLoop
@@CopyDone:
        mov     [TokenLen],di
        cmp     [LastBackslash],0
        jnz     @@HasPath
        cmp     [SearchPattern],'\'
        jz      @@HasPath
        mov     [NameLen],di
        jmp     @@StartSearch
@@HasPath:
        mov     ax,di
        inc     [LastBackslash]
        sub     ax,[LastBackslash]
        mov     [NameLen],ax
@@StartSearch:
        pop     es
        cmp     [ListMatches],1
        jnz     @@NoListing1
        call    ScrollUp
@@NoListing1:
        call    BuildCompletion
        cmp     [ListMatches],1
        jnz     @@Exit
        call    ScrollUp
@@Exit:
        jmp     @@Return
@@Abort:
        pop     es
@@Return:
        ret
ExpandToken     ENDP

; -----------------------------------------------------------------------------
; BuildCompletion - search and build the keys that replace the token
;
; In: DI = length of SearchPattern
;
; Normal token:     search "token*" (and "token*.*" in 8.3 mode).
; First token on
; the command line: search directories "token*" plus "token*.bat",
;                   "token*.com" and "token*.exe".  (A typed extension
;                   breaks this: "PATHEXP.C" becomes "PATHEXP.C*.bat".)
;
; The result in KeyQueue is: Backspace x token length, optional opening
; quote, optional path prefix, FoundName, optional closing quote, and a
; space for a unique file match if OptSpace is set.
; -----------------------------------------------------------------------------
BuildCompletion PROC    NEAR
        mov     [di+SearchPattern],'*'
        inc     di
        mov     [di+SearchPattern],0
        mov     [MatchCount],0
        mov     [MatchIsDir],0
        mov     [NeedQuotes],0
        cmp     [ExecOnly],1
        jz      @@ExecOnlySearch
        mov     [SearchAttr],0F7h               ; LFN: all attributes allowed
        call    FindMatches
        cmp     [OptLFN],1
        jz      @@CheckMatches
        mov     [di+SearchPattern],'.'
        inc     di
        mov     [di+SearchPattern],'*'
        inc     di
        mov     [di+SearchPattern],0
        call    FindMatches
@@CheckMatches:
        cmp     [MatchCount],0
        jnz     @@HaveMatches
        jmp     @@Return
@@ExecOnlySearch:
        mov     [SearchAttr],10F7h              ; LFN: directories only
        call    FindMatches
        xor     ch,ch
        mov     ax,offset SearchPattern
        add     di,ax
        mov     cl,05h
        mov     si,offset ExtBat
        rep movsb
        mov     [SearchAttr],0F7h
        call    FindMatches
        sub     di,04h
        mov     cl,03h
        mov     si,offset ExtCom
        rep movsb
        call    FindMatches
        sub     di,03h
        mov     cl,03h
        mov     si,offset ExtExe
        rep movsb
        call    FindMatches
        cmp     [MatchCount],0
        jz      @@Return
@@HaveMatches:
        cmp     [ListMatches],1
        jz      @@Return
        xor     di,di
@@ScanPattern:
        cmp     [di+SearchPattern],' '
        jnz     @@NextPatternChar
        mov     [NeedQuotes],1
@@NextPatternChar:
        inc     di
        cmp     [di+SearchPattern],0
        jnz     @@ScanPattern
        xor     di,di
@@ScanResult:
        cmp     [di+FoundName],' '
        jnz     @@NextResultChar
        mov     [NeedQuotes],1
@@NextResultChar:
        inc     di
        cmp     [di+FoundName],0
        jnz     @@ScanResult
        mov     [CopyPrefix],0
        mov     [OpenQuote],0
        mov     [CloseQuote],0
        mov     cx,[NameLen]
        cmp     [QuoteCount],1
        jc      @@NotQuotedYet
        cmp     [NeedQuotes],1
        jnz     @@NotQuotedYet
        inc     cx
        mov     [CloseQuote],1
@@NotQuotedYet:
        cmp     [QuoteCount],0
        ja      @@QuoteChecked
        cmp     [NeedQuotes],1
        jnz     @@QuoteChecked
        mov     cx,[TokenLen]
        mov     [CopyPrefix],1
        mov     [OpenQuote],1
        mov     [CloseQuote],1
@@QuoteChecked:
        cmp     [QuoteCount],1
        jc      @@EmitBackspaces
        cmp     [NeedQuotes],0
        jnz     @@EmitBackspaces
        mov     cx,[TokenLen]
        add     cx,[QuoteCount]
        mov     [CopyPrefix],1
@@EmitBackspaces:
        mov     al,08h                          ; Backspace
        mov     di,offset KeyQueue
        add     di,[QueueStart]
        rep stosb
        sub     di,offset KeyQueue
        cmp     [OpenQuote],1
        jnz     @@NoOpenQuote
        mov     [di+KeyQueue],'"'
        inc     di
@@NoOpenQuote:
        cmp     [CopyPrefix],1
        jnz     @@CopyName
        xor     si,si                           ; re-type the path prefix
@@CopyPrefix:
        mov     ah,[si+SearchPattern]
        mov     [di+KeyQueue],ah
        cmp     si,[LastBackslash]
        jnc     @@CopyName
        inc     si
        inc     di
        jmp     @@CopyPrefix
@@CopyName:
        xor     si,si
@@CopyNameLoop:
        mov     ah,[si+FoundName]
        mov     [di+KeyQueue],ah
        cmp     ah,0
        jz      @@NameCopied
        inc     si
        inc     di
        jmp     @@CopyNameLoop
@@NameCopied:
        cmp     [CloseQuote],1
        jnz     @@NoCloseQuote
        mov     [di+KeyQueue],'"'
        inc     di
        mov     [di+KeyQueue],0
@@NoCloseQuote:
        cmp     [OptSpace],1
        jnz     @@Return
        cmp     [MatchCount],1
        jnz     @@Return
        cmp     [MatchIsDir],0
        jnz     @@Return
        mov     [di+KeyQueue],' '               ; final space
        inc     di
        mov     [di+KeyQueue],0
@@Return:
        ret
BuildCompletion ENDP

; -----------------------------------------------------------------------------
; FindMatches - search SearchPattern with the 8.3 or the LFN API
; -----------------------------------------------------------------------------
FindMatches     PROC    NEAR
        cmp     [OptLFN],1
        jz      @@UseLFN
        call    Search83
        jmp     @@Return
@@UseLFN:
        call    SearchLFN
@@Return:
        ret
FindMatches     ENDP

; -----------------------------------------------------------------------------
; Search83 - INT 21h/4Eh, 4Fh
;
; Uses the PSP:0080h of the resident copy as a private DTA.  FoundName gets
; the first match, then the common prefix of all matches (13 bytes are
; compared).  Note: CX is fixed at 0010h, SearchAttr is ignored, so a
; "directories only" search also returns files in 8.3 mode.
; -----------------------------------------------------------------------------
Search83        PROC    NEAR
        push    di
        push    es
        mov     ah,2Fh                          ; get current DTA
        int     21h
        mov     [OldDtaSeg],es
        mov     [OldDtaOfs],bx
        pop     es
        push    ds
        mov     ah,1Ah                          ; set private DTA
        mov     dx,[DtaOfs]
        mov     ds,[DtaSeg]
        int     21h
        pop     ds
        mov     ah,4Eh
        mov     cx,10h                          ; files and directories
        mov     dx,offset SearchPattern
        int     21h
        jc      @@RestoreDta
@@GotMatch:
        inc     [MatchCount]                    ; byte counter!
        push    es
        mov     si,[DtaOfs]
        mov     es,[DtaSeg]
        add     si,1Eh                          ; DTA+1Eh: file name
        xor     di,di
@@CopyFound:
        cmp     byte ptr es:[si],0
        jz      @@CopiedFound
        mov     ah,es:[si]
        mov     [di+FoundName],ah
        inc     si
        inc     di
        jmp     @@CopyFound
@@CopiedFound:
        pop     es
        cmp     [ListMatches],1
        jnz     @@NotListing
        call    DumpMatch
        jmp     @@FindNext
@@NotListing:
        cmp     [MatchCount],1
        jz      @@FirstMatch
        mov     cx,0Dh
        mov     si,offset PrevName
        mov     di,offset FoundName
        repe cmpsb                              ; common prefix of 8.3 names
        sub     di,offset FoundName
        dec     di
@@FirstMatch:
        push    es
        mov     es,[DtaSeg]
        mov     si,[DtaOfs]
        add     si,15h                          ; DTA+15h: attribute
        mov     ah,es:[si]
        pop     es
        test    ah,10h                          ; directory?
        jz      @@Terminate
        mov     [MatchIsDir],1
        cmp     [MatchCount],1
        jnz     @@Terminate
        cmp     [OptBackslash],1
        jnz     @@Terminate
        mov     [di+FoundName],'\'              ; final backslash
        inc     di
@@Terminate:
        mov     [di+FoundName],0
        cmp     [FoundName],'.'                 ; skip "."
        jnz     @@SavePrev
        cmp     [FoundName+1],0
        jnz     @@SavePrev
        mov     [FoundName],0
@@SavePrev:
        xor     di,di
@@SavePrevLoop:
        mov     ah,[di+FoundName]
        mov     [di+PrevName],ah
        inc     di
        cmp     ah,0
        jnz     @@SavePrevLoop
@@FindNext:
        mov     ah,4Fh
        int     21h
        jc      @@RestoreDta
        jmp     @@GotMatch
@@RestoreDta:
        push    ds
        mov     ah,1Ah
        mov     dx,[OldDtaOfs]
        mov     ds,[OldDtaSeg]
        int     21h
        pop     ds
        pop     di
        ret
Search83        ENDP

; -----------------------------------------------------------------------------
; SearchLFN - INT 21h/714Eh, 714Fh, 71A1h
;
; Same as Search83 with long names; the prefix comparison is done in lower
; case.  If the LFN API is missing (AX=7100h), OptLFN is switched off for
; good.
; -----------------------------------------------------------------------------
SearchLFN       PROC    NEAR
        push    di
        mov     ax,714Eh
        mov     cx,[SearchAttr]
        xor     si,si
        mov     dx,offset SearchPattern
        mov     di,offset LfnFindData
        int     21h
        mov     [LfnHandle],ax
        jnc     @@GotMatch
        cmp     ax,7100h
        jnz     @@CloseSearch
@@NoLfnApi:
        mov     [OptLFN],0
        jmp     @@CloseSearch
@@GotMatch:
        inc     [MatchCount]
        xor     di,di
@@CopyFound:
        cmp     [di+LfnName],0
        jz      @@CopiedFound
        mov     ah,[di+LfnName]
        mov     [di+FoundName],ah
        inc     di
        jmp     @@CopyFound
@@CopiedFound:
        mov     [di+FoundName+1],0              ; (one byte too far, harmless)
        cmp     [ListMatches],1
        jnz     @@NotListing
        call    DumpMatch
        jmp     @@FindNext
@@NotListing:
        cmp     [MatchCount],1
        jz      @@FirstMatch
        mov     di,0FFFFh
@@LowerLoop:
        inc     di
        cmp     [di+LfnName],0
        jz      @@Compare
        cmp     [di+LfnName],'A'
        jc      @@LowerLoop
        cmp     [di+LfnName],'Z'
        ja      @@LowerLoop
        add     [di+LfnName],20h
        jmp     @@LowerLoop
@@Compare:
        mov     cx,0103h
        mov     si,offset PrevName
        mov     di,offset LfnName
        repe cmpsb                              ; common prefix of long names
        sub     di,offset LfnName
        dec     di
        cmp     [di+LfnName],' '
        jnz     @@FirstMatch
        mov     [NeedQuotes],1
@@FirstMatch:
        test    word ptr [LfnFindData],10h      ; directory?
        jz      @@Terminate
        mov     [MatchIsDir],1
        cmp     [MatchCount],1
        jnz     @@Terminate
        cmp     [OptBackslash],1
        jnz     @@Terminate
        mov     [di+FoundName],'\'
        inc     di
@@Terminate:
        mov     [di+FoundName],0
        cmp     [FoundName],'.'
        jnz     @@SavePrev
        cmp     [FoundName+1],0
        jnz     @@SavePrev
        mov     [FoundName],0
@@SavePrev:
        xor     di,di
@@SavePrevLoop:
        mov     ah,[di+FoundName]
        cmp     ah,'A'
        jc      @@StoreLower
        cmp     ah,'Z'
        ja      @@StoreLower
        add     ah,20h
@@StoreLower:
        mov     [di+PrevName],ah
        inc     di
        cmp     ah,0
        jnz     @@SavePrevLoop
@@FindNext:
        mov     ax,714Fh
        mov     bx,[LfnHandle]
        xor     si,si
        mov     di,offset LfnFindData
        int     21h
        jnc     @@GotMatch
@@CloseSearch:
        mov     ax,71A1h
        mov     bx,[LfnHandle]
        int     21h
        pop     di
        ret
SearchLFN       ENDP

; -----------------------------------------------------------------------------
; DumpMatch / ScrollUp - unfinished double-TAB match listing
;
; Only reached with ListMatches=1, which is never set (see Int09Handler).
; DumpMatch does not work as written: SI is never advanced and the end
; pointer is loaded from the text.  ScrollUp scrolls an 80x51 window.
; -----------------------------------------------------------------------------
DumpMatch       PROC    NEAR
        pusha
        mov     ah,03h
        xor     bh,bh
        int     10h                             ; get cursor position
        mov     ah,dh
        mov     bl,0A0h
        mul     bl
        mov     si,ax
        push    0B800h
        pop     es
        mov     ax,offset FoundName
        mov     dx,word ptr [di+FoundName]
@@DumpLoop:
        cmp     ax,dx
        jc      @@DumpDone
        push    si
        mov     si,ax
        mov     bh,[si]
        pop     si
        mov     es:[si],bh
        add     ax,2
        jmp     @@DumpLoop
@@DumpDone:
        call    ScrollUp
        popa
        ret
DumpMatch       ENDP

ScrollUp        PROC    NEAR
        push    ax
        push    dx
        mov     ah,06h                          ; scroll up one line
        mov     al,1
        mov     bh,07h
        mov     ch,0
        mov     cl,0
        mov     dh,32h
        mov     dl,50h
        int     10h
        pop     dx
        pop     ax
        ret
ScrollUp        ENDP

; -----------------------------------------------------------------------------
; GetCursorOffset - AX = video offset of the cursor on page 0
;
; Note: ADD BL,BL overflows with 128 or more columns.
; -----------------------------------------------------------------------------
GetCursorOffset PROC    NEAR
        push    bx
        push    cx
        mov     ah,03h
        xor     bh,bh
        int     10h                             ; get cursor position
        push    es
        push    40h
        pop     es
        mov     si,4Ah
        mov     bx,es:[si]                      ; BIOS: number of columns
        pop     es
        mov     al,dh
        add     bl,bl
        mul     bl
        xor     dh,dh
        add     dx,dx
        add     ax,dx
        pop     cx
        pop     bx
        ret
GetCursorOffset ENDP


;=============================================================================
; Resident data
; (the zero-filled buffers are part of the .COM file, there is no BSS)
;=============================================================================

ExpandPending   db      0                       ; TAB seen, expansion requested
IdleBusy        db      0                       ; re-entrancy guard of the INT 28h handler
InjectActive    db      0                       ; keystroke injection running: keys swallowed, cursor hidden
TSRDisabled     db      0                       ; /D, /d
IdleDelay       dw      0                       ; INT 28h calls to wait before the next step
ListMatches     db      0                       ; double-TAB match listing; never set to 1 (feature disabled)
LastScanCode    db      0                       ; previous raw scan code from port 60h

; Buffers
SearchPattern   db      0201h dup (0)           ; token typed by the user + wildcards
KeyQueue        db      0401h dup (0)           ; keys to inject: ASCII, or 0FFh followed by a scan code
QueuePos        dw      0                       ; next KeyQueue byte to inject
QueueStart      dw      0                       ; KeyQueue offset after the cursor-right keys

; Key macro queued on TAB, copied to KeyQueue
TabMacro        db      04h,08h,0FFh,47h,0      ; length, Backspace, Home (0FFh,47h), end
CrLf            db      0Dh,0Ah,24h             ; unused
LineStart       dw      0                       ; video offset of the input start (cursor after Home)
TabCursor       dw      0                       ; video offset of the cursor when TAB was hit
LastBackslash   dw      0                       ; index of the last backslash in the token
NameLen         dw      0                       ; length of the file name part of the token
TokenLen        dw      0                       ; length of the token without quotes
CursorPending   db      0                       ; expansion done, cursor must be shown again
FoundName       db      010Ah dup (0)           ; current match / common prefix of all matches
PrevName        db      010Ah dup (0)           ; previous match, used for the common prefix

; Search state and options (the options are changed by the installer)
MatchCount      db      0                       ; number of matches (byte!)
MatchIsDir      db      0                       ; a directory was found
ExecOnly        db      0                       ; token starts the command line: executables and directories only
Unused110A      db      0                       ; never referenced
CopyPrefix      db      0                       ; re-type the path prefix of the token
OptSpace        db      1                       ; /S: append a space to a final match
OptBackslash    db      1                       ; /P: append a backslash to a directory
OptLFN          db      1                       ; /L: use the long filename API
ExtBat          db      '.bat',0                
ExtCom          db      'com'                   
ExtExe          db      'exe'                   
DtaSeg          dw      0                       ; private DTA (PSP:0080h of the resident copy)
DtaOfs          dw      0                       
OldDtaSeg       dw      0                       ; DTA of the interrupted program
OldDtaOfs       dw      0                       
InDosSeg        dw      0                       ; InDOS flag pointer (INT 21h/34h)
InDosOfs        dw      0                       

; Search buffers
LfnFindData     db      2Ch dup (0)             ; LFN find data record (INT 21h/714Eh)
LfnName         db      0112h dup (0)           ; long file name inside the find data record
LfnHandle       dw      0                       ; LFN search handle
SearchAttr      dw      0                       ; LFN attributes: CL allowed, CH required
InQuote         db      0                       ; scanning inside quotes
NeedQuotes      db      0                       ; pattern or match contains a space
OpenQuote       db      0                       ; emit an opening quote
CloseQuote      db      0                       ; emit a closing quote
QuoteCount      dw      0                       ; quotes found in the token

; End of the resident part.  Everything below is freed by INT 21h/31h.
ResidentEnd     LABEL   BYTE

; =============================================================================
; Installer
;
; Prints the banner, parses the options into this copy, then:
; - resident copy found:  report status, update its options or uninstall
; - no resident copy:     check DOSKEY (INT 2Fh/4800h), hook INT 09h, 21h,
;                         28h, free the environment, test the LFN API and
;                         stay resident with INT 21h/31h.
; =============================================================================
Install         PROC    NEAR
        cld
        mov     ah,09h
        mov     dx,offset MsgBanner
        int     21h
        call    ParseOptions
        ; /H or /?
        cmp     [HelpReq],1
        jnz     @@NoHelp
        mov     ah,09h
        mov     dx,offset MsgSyntax
        int     21h
        mov     ax,4C00h
        int     21h
        ; Get the InDOS pointer
@@NoHelp:
        mov     ah,34h
        int     21h                             ; ES:BX -> InDOS flag
        mov     [InDosSeg],es
        mov     [InDosOfs],bx
        ; Installation check (see Int21Handler)
        mov     ax,4711h
        mov     dx,0815h
        mov     si,offset Signature
        int     21h
        mov     es,ax
        mov     di,offset Signature
        mov     si,di
        mov     cl,[si]
        xor     ch,ch
        repe cmpsb
        jnz     @@CheckVectors
        mov     [ResidentFound],1
        ; Save the current vectors and check whether they still point to the
        ; resident copy (CX = its segment)
@@CheckVectors:
        push    es
        pop     cx
        mov     ax,3509h
        int     21h
        mov     word ptr [OldInt09],bx
        mov     word ptr [OldInt09+2],es
        cmp     bx,offset Int09Handler
        jnz     @@Int09Hooked
        cmp     word ptr [OldInt09+2],cx
        jnz     @@Int09Hooked
        jmp     @@CheckInt21
@@Int09Hooked:
        mov     [CanUninstall],0
@@CheckInt21:
        mov     ax,3521h
        int     21h
        mov     word ptr [OldInt21],bx
        mov     word ptr [OldInt21+2],es
        cmp     bx,offset Int21Handler
        jnz     @@Int21Hooked
        cmp     word ptr [OldInt21+2],cx
        jnz     @@Int21Hooked
        jmp     @@CheckInt28
@@Int21Hooked:
        mov     [CanUninstall],0
@@CheckInt28:
        mov     ax,3528h
        int     21h
        mov     word ptr [OldInt28],bx
        mov     word ptr [OldInt28+2],es
        cmp     bx,offset Int28Handler
        jnz     @@Int28Hooked
        cmp     word ptr [OldInt28+2],cx
        jnz     @@Int28Hooked
        jmp     @@VectorsChecked
@@Int28Hooked:
        mov     [CanUninstall],0
@@VectorsChecked:
        cmp     [ResidentFound],0
        jnz     @@AlreadyResident
        cmp     [UninstallReq],1
        jnz     @@DoInstall
        mov     ah,09h
        mov     dx,offset MsgNoResident
        int     21h
        mov     ax,4C00h
        int     21h
@@DoInstall:
        mov     ah,09h
        mov     dx,offset MsgInstalling
        int     21h
        ; DOSKEY installed?
        mov     ax,4800h
        int     2Fh                             ; DOSKEY installation check
        cmp     al,0
        jnz     @@DosKeyOk
        mov     ah,09h
        mov     dx,offset MsgFailed
        int     21h
        mov     dx,offset MsgNoDosKey
        int     21h
        mov     ax,4C00h
        int     21h
        ; Remember the DTA (PSP:0080h) as private DTA of the resident copy
@@DosKeyOk:
        mov     ah,2Fh
        int     21h
        mov     [DtaSeg],es
        mov     [DtaOfs],bx
        ; Hook the interrupts
        mov     ax,2509h
        mov     dx,offset Int09Handler
        int     21h
        mov     ax,2521h
        mov     dx,offset Int21Handler
        int     21h
        mov     ax,2528h
        mov     dx,offset Int28Handler
        int     21h
        ; Free the environment
        mov     es,word ptr cs:[2Ch]
        mov     ah,49h                          ; free memory
        int     21h
        mov     ah,09h
        mov     dx,offset MsgDone
        int     21h
        push    cs
        pop     es
        mov     ah,09h
        mov     dx,offset MsgCheckLFN
        int     21h
        ; Test the LFN API with a search for "*"
        mov     [SearchPattern],'*'
        mov     [SearchPattern+1],0
        mov     ax,714Eh
        mov     cx,0FFh
        xor     si,si
        mov     dx,offset SearchPattern
        mov     di,offset LfnFindData
        int     21h
        push    ax
        jnc     @@LfnOk
        cmp     ax,7100h
        jnz     @@LfnOk
        mov     [OptLFN],0
        mov     ah,09h
        mov     dx,offset MsgFailed
        int     21h
        jmp     @@CloseLfnTest
@@LfnOk:
        mov     ah,09h
        mov     dx,offset MsgEnabled
        int     21h
        ; Also called with the error code in BX when the search failed
@@CloseLfnTest:
        mov     ax,71A1h
        pop     bx
        int     21h
        call    ShowStatus
        ; Stay resident: (ResidentEnd SHR 4) + 1 = 127h paragraphs
        mov     ax,3100h
        mov     dx,offset ResidentEnd
        shr     dx,04h                          ; 80186+
        inc     dx
        int     21h                             ; terminate and stay resident
@@AlreadyResident:
        mov     es,cx
        mov     ah,09h
        mov     dx,offset MsgActive
        int     21h
        cmp     [OptionsGiven],1
        jz      @@UpdateOptions
        mov     ah,09h
        mov     dx,offset MsgReporting
        int     21h
        call    ShowStatus
        mov     ax,4C00h
        int     21h
@@UpdateOptions:
        cmp     [UninstallReq],0
        jnz     @@DoUninstall
        mov     ah,09h
        mov     dx,offset MsgUpdating
        int     21h
        call    ParseOptions
        call    ShowStatus
        mov     ax,4C00h
        int     21h
@@DoUninstall:
        mov     ah,09h
        mov     dx,offset MsgRemoving
        int     21h
        ; Uninstall only if no other TSR has hooked one of the vectors since
        cmp     [CanUninstall],1
        jnz     @@CannotUninstall
        push    ds
        mov     ax,2509h
        mov     ds,word ptr es:[OldInt09+2]
        mov     dx,word ptr es:[OldInt09]
        int     21h
        mov     ax,2521h
        mov     ds,word ptr es:[OldInt21+2]
        mov     dx,word ptr es:[OldInt21]
        int     21h
        mov     ax,2528h
        mov     ds,word ptr es:[OldInt28+2]
        mov     dx,word ptr es:[OldInt28]
        int     21h
        pop     ds
        mov     ah,49h
        int     21h                             ; free the resident copy
        mov     ah,09h
        mov     dx,offset MsgDone
        int     21h
        jmp     @@Exit
        ; Cannot uninstall: disable the resident copy instead
@@CannotUninstall:
        mov     es:[TSRDisabled],1
        mov     ah,09h
        mov     dx,offset MsgDisabling
        int     21h
        mov     dx,offset MsgHooked
        int     21h
@@Exit:
        mov     ax,4C00h
        int     21h
Install         ENDP

; -----------------------------------------------------------------------------
; ParseOptions - parse the command tail at PSP:0080h
;
; Options are written through ES, so the same routine changes this copy
; (ES=CS) or the resident copy.  Several letters may follow one "-" or "/"
; (e.g. /DSP).  An unknown letter is patched into MsgUnknownOpt.
; -----------------------------------------------------------------------------
ParseOptions    PROC    NEAR
        mov     si,80h
        xor     ch,ch
        mov     cl,[si]
        add     cx,80h
        inc     si
@@ScanLoop:
        cmp     si,cx
        ja      @@Return
        cmp     byte ptr [si],'-'               ; option character?
        jz      @@NextOption
        cmp     byte ptr [si],'/'
        jz      @@NextOption
        inc     si
        jmp     @@ScanLoop
@@NextOption:
        inc     si
        cmp     byte ptr [si],21h
        jc      @@ScanLoop
        mov     [OptionsGiven],1
        cmp     byte ptr [si],'D'
        jnz     @@NotD
        mov     es:[TSRDisabled],1              ; disable
        jmp     @@NextOption
@@NotD:
        cmp     byte ptr [si],'d'
        jnz     @@NotLowerD
        mov     es:[TSRDisabled],0              ; enable
        jmp     @@NextOption
@@NotLowerD:
        cmp     byte ptr [si],'H'
        jz      @@Help
        cmp     byte ptr [si],'h'
        jz      @@Help
        cmp     byte ptr [si],'?'
        jz      @@Help
        jmp     @@NotHelp
@@Help:
        mov     [HelpReq],1
        jmp     @@NextOption
@@NotHelp:
        cmp     byte ptr [si],'L'
        jnz     @@NotL
        mov     es:[OptLFN],1
        jmp     @@NextOption
@@NotL:
        cmp     byte ptr [si],'l'
        jnz     @@NotLowerL
        mov     es:[OptLFN],0
        jmp     @@NextOption
@@NotLowerL:
        cmp     byte ptr [si],'P'
        jnz     @@NotP
        mov     es:[OptBackslash],1
        jmp     @@NextOption
@@NotP:
        cmp     byte ptr [si],'p'
        jnz     @@NotLowerP
        mov     es:[OptBackslash],0
        jmp     @@NextOption
@@NotLowerP:
        cmp     byte ptr [si],'S'
        jnz     @@NotS
        mov     es:[OptSpace],1
        jmp     @@NextOption
@@NotS:
        cmp     byte ptr [si],'s'
        jnz     @@NotLowerS
        mov     es:[OptSpace],0
        jmp     @@NextOption
@@NotLowerS:
        cmp     byte ptr [si],'U'
        jz      @@Uninstall
        cmp     byte ptr [si],'u'
        jz      @@Uninstall
        jmp     @@Unknown
@@Uninstall:
        mov     [UninstallReq],1
        jmp     @@NextOption
@@Unknown:
        mov     ah,[si]
        mov     [UnknownOptChar],ah
        mov     ah,09h
        mov     dx,offset MsgUnknownOpt
        int     21h
        mov     ax,4C00h
        int     21h
@@Return:
        ret
ParseOptions    ENDP

; -----------------------------------------------------------------------------
; ShowStatus - print the options of the copy at ES
; -----------------------------------------------------------------------------
ShowStatus      PROC    NEAR
        mov     di,offset StatDisabled
        cmp     es:[TSRDisabled],1
        jnz     @@NotDisabled
        mov     si,offset StrYes
        jmp     @@ShowDisabled
@@NotDisabled:
        mov     si,offset StrNo
@@ShowDisabled:
        call    CopyStatusWord
        mov     di,offset StatBackslash
        cmp     es:[OptBackslash],1
        jnz     @@SepOff
        mov     si,offset StrOn
        jmp     @@ShowSep
@@SepOff:
        mov     si,offset StrOff
@@ShowSep:
        call    CopyStatusWord
        mov     di,offset StatLFN
        cmp     es:[OptLFN],1
        jnz     @@LfnOff
        mov     si,offset StrOn
        jmp     @@ShowLfn
@@LfnOff:
        mov     si,offset StrOff
@@ShowLfn:
        call    CopyStatusWord
        mov     di,offset StatSpace
        cmp     es:[OptSpace],1
        jnz     @@SpaceOff
        mov     si,offset StrOn
        jmp     @@ShowSpace
@@SpaceOff:
        mov     si,offset StrOff
@@ShowSpace:
        call    CopyStatusWord
        mov     ah,09h
        mov     dx,offset MsgStatus
        int     21h
        ret
ShowStatus      ENDP

CopyStatusWord  PROC    NEAR
        push    es
        push    cs
        pop     es
        mov     cx,03h
        rep movsb
        pop     es
        ret
CopyStatusWord  ENDP


;=============================================================================
; Installer data (not resident)
;=============================================================================


; Messages (INT 21h/09h, terminated with $)
MsgBanner       LABEL   BYTE
                db      'Path Expand v0.05b:0021; Copyright (c) by Tobias Melchers <tmelchers@gmx.net>',0Dh,0Ah
                db      0Dh,0Ah
                db      'This version is a beta release! Please do not distribute!',0Dh,0Ah
                db      'If you encounter any bugs please report to <tmelchers@gmx.net>',0Dh,0Ah
                db      0Dh,0Ah
                db      '$'

; No "$": runs on into MsgSyntax.  The offending option letter is
; written to UnknownOptChar.
MsgUnknownOpt   LABEL   BYTE
                db      'Error: unknown command-line option ("'
UnknownOptChar  LABEL   BYTE
                db      ' ") specified!',0Dh,0Ah
MsgSyntax       LABEL   BYTE
                db      0Dh,0Ah
                db      'Syntax: PATHEXP.COM [<-|/><option>]',0Dh,0Ah
                db      0Dh,0Ah
                db      '  Options:',0Dh,0Ah
                db      '    -D,-d           Toggles TSR disabled switch',0Dh,0Ah
                db      '    -H,-?           Displays this screen',0Dh,0Ah
                db      '    -L,-l           Toggles long filename support',0Dh,0Ah
                db      '    -P,-p           Toggles adding of final path separator',0Dh,0Ah
                db      '    -S,-s           Toggles adding of final space',0Dh,0Ah
                db      '    -U              Tries to remove the resident copy',0Dh,0Ah
                db      0Dh,0Ah
                db      'Note: Some options are case sensitive. When altering a switch an uppercase ',0Dh,0Ah
                db      '      letter will enable the option while a lowercase letter will disable it.',0Dh,0Ah
                db      '$'

; Status template; the three letter values are copied to Stat...
MsgStatus       LABEL   BYTE
                db      0Dh,0Ah
                db      'TSR status-report:',0Dh,0Ah
                db      '      TSR disabled               : '
StatDisabled    LABEL   BYTE
                db      '   ',0Dh,0Ah
                db      '      Long filename support      : '
StatLFN         LABEL   BYTE
                db      '   ',0Dh,0Ah
                db      '      Final path separator adding: '
StatBackslash   LABEL   BYTE
                db      '   ',0Dh,0Ah
                db      '      Final space adding         : '
StatSpace       LABEL   BYTE
                db      '   ',0Dh,0Ah
                db      '$'
MsgActive       LABEL   BYTE
                db      'Active copy detected; $'
MsgRemoving     LABEL   BYTE
                db      'attempting removal ...$'
MsgReporting    LABEL   BYTE
                db      'reporting status ...',0Dh,0Ah
                db      '$'
MsgUpdating     LABEL   BYTE
                db      'updating options ...',0Dh,0Ah
                db      '$'
MsgInstalling   LABEL   BYTE
                db      'No active copy detected; attempting installation ...$'
MsgCheckLFN     LABEL   BYTE
                db      'Checking for long filename support ...$'

; Three letter status words
StrOn           LABEL   BYTE
                db      'on '
StrOff          LABEL   BYTE
                db      'off'
StrYes          LABEL   BYTE
                db      'yes'
StrNo           LABEL   BYTE
                db      'no '
MsgDone         LABEL   BYTE
                db      'done',0Dh,0Ah
                db      '$'
MsgEnabled      LABEL   BYTE
                db      'enabled',0Dh,0Ah
                db      '$'
MsgFailed       LABEL   BYTE
                db      'failed',0Dh,0Ah
                db      '$'
MsgNoResident   LABEL   BYTE
                db      'Error: no resident copy detected!',0Dh,0Ah
                db      '$'
MsgHooked       LABEL   BYTE
                db      'Error: either int 08h, 21h or 28h has been hooked by another TSR!',0Dh,0Ah
                db      '$'
MsgDisabling    LABEL   BYTE
                db      'failed, disabling TSR',0Dh,0Ah
                db      '$'
MsgNoDosKey     LABEL   BYTE
                db      'Error: DosKey not installed!',0Dh,0Ah
                db      '$'
ResidentFound   db      0                       ; copy already resident
CanUninstall    db      1                       ; all vectors still point to the resident copy
OptionsGiven    db      0                       ; command line contained options
UninstallReq    db      0                       ; /U given
HelpReq         db      0                       ; /H or /? given

                END     Start

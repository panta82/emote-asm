// emote-asm, an emoji picker for X11 in x86-64 assembly.
// A rewrite of Emote, Copyright (C) Tom Watson and contributors.
// Written by Claude Opus 5.6, an AI model by Anthropic.
// GPL-3.0-or-later, see LICENSE.md.
//
// No libc and no Xlib: Linux system calls and the X11 wire protocol only.
//
// How it opens fast
//   * The next picture is always already drawn into a server-side pixmap
//     (`back`). Opening sends one write(): move, map, copy, grab.
//   * The window is override-redirect, so no window manager round trip.
//   * Everything needed to open is mlock()ed and cannot be swapped out.
//
// Conventions
//   * r15 always points at the end of the pending X requests in `outbuf`.
//   * rbx, rbp, r12, r13 and r14 survive calls. All other registers do not.
//   * Arguments go in edi, esi, edx, ecx, r8, r9. Results come back in eax.

#include "assets.h"

// ---- layout, in pixels -------------------------------------------------
#define WIN_W       515
#define WIN_H       500
#define COLS        10
#define CELL_W      49
#define GRID_X      12
#define ROW_H       46
#define TITLE_H     44
#define VIEW_Y      122
#define VIEW_H      310
#define FOOT_Y      432
#define ENTRY_X     12
#define ENTRY_Y     14
#define NAV_X       14
#define NAV_Y       74
#define NAV_DX      54
#define NAV_SIZE    36
#define WHEEL_STEP  92
#define PAGE_ROWS   6
#define EMOJI_BYTES (EMOJI_W * EMOJI_H * 4)

// ---- limits ------------------------------------------------------------
#define MAX_QUERY   32
#define MAX_APPEND  64
#define MAX_ROWS    512
#define MAX_KEYS    4
#define MAX_MONS    8
#define OUT_SIZE    131072
#define OUT_HIGH    65536
#define IN_SIZE     131072
#define FILE_SIZE   131072
#define CLIP_SIZE   ((MAX_APPEND + 1) * STR_MAX + 16)
// A keyboard grab blocks the screen locker, so never hold one unattended.
#ifndef IDLE_MS
#define IDLE_MS     60000
#endif
// Save this long after the last event, so a slow disk cannot delay the paste.
#define SAVE_MS     1000
// Auto-repeat is a release and a press with the same timestamp.
#define REPEAT_MS   2

#define ROW_EMOJI   0xff
#define TITLE_SEARCH 9

// ---- resource ids, added to the base the server hands out --------------
#define R_WIN       0
#define R_BACK      1
#define R_ATLAS     2
#define R_GC        3
#define R_GC32      4
#define R_PBACK     5
#define R_PATLAS    6
#define R_FONT      8
#define R_COLOUR    16

#define F_BODY      0
#define F_BOLD      1
#define F_SHAPE     2
#define N_FONTS     3

// ---- system calls ------------------------------------------------------
#define SYS_read    0
#define SYS_write   1
#define SYS_open    2
#define SYS_close   3
#define SYS_poll    7
#define SYS_madvise 28
#define SYS_socket  41
#define SYS_connect 42
#define SYS_exit    60
#define SYS_rename  82
#define SYS_mkdir   83
#define SYS_mlock   149

// ---- X11 ---------------------------------------------------------------
#define M_SHIFT     0x01
#define M_CTRL      0x04
#define M_ALT       0x08
#define M_SUPER     0x40
#define M_ALL       (M_SHIFT | M_CTRL | M_ALT | M_SUPER)

.intel_syntax noprefix

.macro OS nr
    mov     eax, \nr
    syscall
.endm

// Load a resource id.
.macro XID reg, res
    mov     \reg, dword ptr [idbase]
    add     \reg, \res
.endm

// Start a core request at r15. `words` is its length in 4-byte units.
.macro REQ op, data, words
    mov     dword ptr [r15], (\op) | ((\data) << 8) | ((\words) << 16)
.endm

// Start an extension request at r15. Clobbers eax.
.macro XREQ major, minor, words
    movzx   eax, byte ptr [\major]
    or      eax, ((\minor) << 8) | ((\words) << 16)
    mov     dword ptr [r15], eax
.endm

.macro SENT words
    add     r15, (\words) * 4
    inc     dword ptr [seq]
.endm

// ========================================================================
.text
.globl _start
_start:
    mov     rbp, rsp
    lea     r15, [outbuf]
    mov     rax, [rbp]
    lea     rax, [rbp + rax * 8 + 16]
    mov     [envp], rax
    lea     rax, [pal_light]
    mov     [pal], rax

    lea     r12, [rbp + 16]
.Lnext_arg:
    mov     rdi, [r12]
    test    rdi, rdi
    jz      .Largs_done
    call    parse_arg
    add     r12, 8
    jmp     .Lnext_arg
.Largs_done:
    cmp     dword ptr [n_keys], 0
    jne     1f
    lea     rdi, [default_key]
    call    parse_arg
1:
    call    lock_memory
    call    x_connect
    call    x_setup
    call    load_state
    call    create_window
    call    upload_atlas
    call    reset_view
    call    draw
    mov     byte ptr [dirty], 0
    jmp     main_loop

// Pin what the open path touches. Failure only costs speed, so just warn.
lock_memory:
    lea     rdi, [_start]
    lea     rsi, [text_end]
    sub     rsi, rdi
    OS      SYS_mlock
    mov     r8, rax
    lea     rdi, [hot_start]
    lea     rsi, [hot_end]
    sub     rsi, rdi
    OS      SYS_mlock
    or      r8, rax
    lea     rdi, [bss_start]
    lea     rsi, [bss_end]
    sub     rsi, rdi
    OS      SYS_mlock
    or      r8, rax
    lea     rdi, [rsp - 8192]
    mov     esi, 8192
    OS      SYS_mlock
    or      rax, r8
    jz      1f
    lea     rsi, [msg_mlock]
    mov     edx, offset msg_mlock_len
    call    warn
1:  ret

// ---- arguments ---------------------------------------------------------
// rdi = "--dark", "--light" or a shortcut such as "ctrl+super+space".
parse_arg:
    mov     eax, [rdi]
    cmp     eax, 0x61642d2d             // "--da"
    jne     1f
    lea     rax, [pal_dark]
    mov     [pal], rax
    ret
1:  cmp     eax, 0x696c2d2d             // "--li"
    jne     1f
    lea     rax, [pal_light]
    mov     [pal], rax
    ret
1:  xor     r8d, r8d                    // modifiers
.Ltoken:
    xor     ecx, ecx
1:  mov     al, [rdi + rcx]
    test    al, al
    jz      2f
    cmp     al, '+'
    je      2f
    inc     ecx
    jmp     1b
2:  test    ecx, ecx
    jz      usage
    cmp     ecx, 1
    je      .Lchar_key
    mov     edx, [rdi]                  // at least 3 bytes and a terminator
    test    al, al
    jz      .Lnamed_key
    cmp     ecx, 3
    jne     1f
    and     edx, 0xffffff
    mov     eax, M_ALT
    cmp     edx, 0x746c61               // "alt"
    je      .Lmodifier
    jmp     usage
1:  mov     eax, M_CTRL
    cmp     edx, 0x6c727463             // "ctrl"
    je      .Lmodifier
    mov     eax, M_SHIFT
    cmp     edx, 0x66696873             // "shif"
    je      .Lmodifier
    mov     eax, M_SUPER
    cmp     edx, 0x65707573             // "supe"
    jne     usage
.Lmodifier:
    or      r8d, eax
    lea     rdi, [rdi + rcx + 1]
    jmp     .Ltoken
.Lnamed_key:
    cmp     edx, 0x63617073             // "spac"
    jne     usage
    mov     edx, 0x20
    jmp     .Lstore_key
.Lchar_key:
    test    al, al
    jnz     usage
    movzx   edx, byte ptr [rdi]
.Lstore_key:
    test    r8d, r8d                    // a bare key would swallow normal typing
    jz      usage
    mov     eax, [n_keys]
    cmp     eax, MAX_KEYS
    jae     usage
    mov     [key_sym + rax * 4], edx
    mov     [key_mods + rax], r8b
    inc     dword ptr [n_keys]
    ret

usage:
    lea     rsi, [msg_usage]
    mov     edx, offset msg_usage_len
    jmp     die

// rdi = name including '=', esi = its length. rax = value or 0.
getenv:
    mov     r8, [envp]
1:  mov     rax, [r8]
    test    rax, rax
    jz      3f
    add     r8, 8
    xor     ecx, ecx
2:  mov     dl, [rdi + rcx]
    cmp     dl, [rax + rcx]
    jne     1b
    inc     ecx
    cmp     ecx, esi
    jb      2b
    add     rax, rcx
3:  ret

// Append the C string rsi at rdi. rdi ends on the terminator.
append_str:
    lodsb
    stosb
    test    al, al
    jnz     append_str
    dec     rdi
    ret

// rsi = message, edx = length
warn:
    mov     edi, 2
    OS      SYS_write
    ret

die:
    call    warn
    mov     edi, 1
    OS      SYS_exit

// ---- connection --------------------------------------------------------
x_connect:
    push    rbx
    push    r12
    push    r13
    push    r14
    lea     rdi, [env_display]
    mov     esi, 8
    call    getenv
    test    rax, rax
    jz      .Lno_display
1:  mov     dl, [rax]                   // skip an optional "unix" host part
    test    dl, dl
    jz      .Lno_display
    inc     rax
    cmp     dl, ':'
    jne     1b
    lea     rdi, [sock_path + sock_prefix_len]
    lea     rbx, [display_no]
    xor     ecx, ecx
2:  mov     dl, [rax + rcx]
    cmp     dl, '0'
    jb      3f
    cmp     dl, '9'
    ja      3f
    mov     [rdi + rcx], dl
    mov     [rbx + rcx], dl
    inc     ecx
    cmp     ecx, 7
    jb      2b
3:  test    ecx, ecx
    jz      .Lno_display
    mov     [display_len], ecx

    mov     edi, 1                      // AF_UNIX
    mov     esi, 0x80001                // SOCK_STREAM | SOCK_CLOEXEC
    xor     edx, edx
    OS      SYS_socket
    test    eax, eax
    js      .Lno_display
    mov     [xfd], eax
    mov     edi, eax
    lea     rsi, [sock_addr]
    mov     edx, 110
    OS      SYS_connect
    test    eax, eax
    js      .Lno_display

    call    find_cookie                 // r12 = name length, r13 = data, r14d = data length
    mov     dword ptr [r15], 0x000b006c // byte order 'l', protocol 11.0
    mov     word ptr [r15 + 4], 0
    mov     [r15 + 6], r12w
    mov     [r15 + 8], r14w
    mov     word ptr [r15 + 10], 0
    add     r15, 12
    test    r12d, r12d
    jz      4f
    lea     rsi, [cookie_name]
    mov     rdi, r15
    mov     ecx, 20                     // 18 characters, padded
    rep movsb
    mov     rsi, r13
    mov     ecx, r14d
    rep movsb
    add     rdi, 3
    and     rdi, -4
    mov     r15, rdi
4:  call    flush

    lea     rdi, [inbuf]
    mov     esi, 8
    call    read_full
    lea     rbx, [inbuf]
    movzx   esi, word ptr [rbx + 6]
    shl     esi, 2
    cmp     esi, IN_SIZE - 8
    ja      .Lno_display
    lea     rdi, [rbx + 8]
    call    read_full
    cmp     byte ptr [rbx], 1
    jne     .Lno_display

    mov     eax, [rbx + 12]
    mov     [idbase], eax
    movzx   eax, word ptr [rbx + 24]    // vendor string
    add     eax, 3
    and     eax, -4
    movzx   ecx, byte ptr [rbx + 29]    // pixmap formats
    lea     rax, [rax + rcx * 8 + 40]
    add     rbx, rax                    // first screen
    mov     eax, [rbx]
    mov     [root], eax
    movzx   eax, word ptr [rbx + 20]
    mov     [mons + 8], eax
    movzx   eax, word ptr [rbx + 22]
    mov     [mons + 12], eax
    mov     dword ptr [n_mons], 1       // until RANDR says otherwise
    cmp     byte ptr [rbx + 38], 24
    lea     rsi, [msg_depth]
    mov     edx, offset msg_depth_len
    jne     die
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
.Lno_display:
    lea     rsi, [msg_display]
    mov     edx, offset msg_display_len
    jmp     die

// Look up this display's MIT-MAGIC-COOKIE-1.
// r12d = auth name length (0 if none), r13 = cookie, r14d = cookie length
find_cookie:
    lea     rdi, [env_xauth]
    mov     esi, 11
    call    getenv
    test    rax, rax
    jnz     1f
    lea     rdi, [env_home]
    mov     esi, 5
    call    getenv
    test    rax, rax
    jz      .Lno_cookie
    mov     rsi, rax
    lea     rdi, [path]
    call    append_str
    lea     rsi, [xauth_file]
    call    append_str
    lea     rax, [path]
1:  mov     rdi, rax
    lea     rsi, [filebuf]
    call    read_file
    test    eax, eax
    jle     .Lno_cookie
    lea     r8, [filebuf]
    lea     r9, [r8 + rax]              // end of data
.Lauth_entry:
    // family, then four counted fields: address, display, name, data
    add     r8, 2
    call    .Lfield                     // address
    call    .Lfield                     // display number
    mov     r10, rsi
    mov     r11d, ecx
    call    .Lfield                     // auth name
    mov     rdx, rsi
    mov     eax, ecx
    call    .Lfield                     // auth data
    cmp     eax, 18
    jne     .Lauth_entry
    test    r11d, r11d                  // an empty number matches every display
    jz      2f
    cmp     r11d, [display_len]
    jne     .Lauth_entry
1:  dec     r11d
    js      2f
    mov     al, [r10 + r11]
    cmp     al, [display_no + r11]
    je      1b
    jmp     .Lauth_entry
2:  mov     rax, [rdx]
    cmp     rax, [cookie_name]          // "MIT-MAGI"
    jne     .Lauth_entry
    mov     r12d, 18
    mov     r13, rsi
    mov     r14d, ecx
    ret
.Lfield:                                // rsi = bytes, ecx = length
    lea     rsi, [r8 + 2]
    cmp     rsi, r9
    ja      1f
    movzx   ecx, word ptr [r8]
    xchg    cl, ch
    lea     r8, [rsi + rcx]
    cmp     r8, r9
    ja      1f
    ret
1:  add     rsp, 8                      // ran off the end: give up on the file
.Lno_cookie:
    xor     r12d, r12d
    xor     r14d, r14d
    ret

// rdi = path, rsi = buffer of FILE_SIZE. eax = bytes read, or negative.
read_file:
    push    rbx
    push    r12
    push    r13
    mov     r12, rsi
    xor     esi, esi
    xor     edx, edx
    OS      SYS_open
    test    eax, eax
    js      3f
    mov     ebx, eax
    xor     r13d, r13d
1:  mov     edi, ebx
    lea     rsi, [r12 + r13]
    mov     edx, FILE_SIZE - 1
    sub     edx, r13d
    jz      2f
    OS      SYS_read
    test    eax, eax
    jle     2f
    add     r13d, eax
    jmp     1b
2:  mov     edi, ebx
    OS      SYS_close
    mov     eax, r13d
3:  pop     r13
    pop     r12
    pop     rbx
    ret

// rdi = buffer, esi = exact size
read_full:
    mov     r8, rdi
    mov     r9d, esi
1:  test    r9d, r9d
    jz      2f
    mov     edi, [xfd]
    mov     rsi, r8
    mov     edx, r9d
    OS      SYS_read
    test    eax, eax
    jle     x_gone
    add     r8, rax
    sub     r9d, eax
    jmp     1b
2:  ret

x_gone:
    lea     rsi, [msg_gone]
    mov     edx, offset msg_gone_len
    jmp     die

// Flush once the buffer is getting full. Called after every request that can
// be repeated many times, so no request ever runs past the end.
room:
    lea     rax, [outbuf + OUT_HIGH]
    cmp     r15, rax
    ja      flush
    ret

flush:
    lea     r8, [outbuf]
1:  mov     rdx, r15
    sub     rdx, r8
    jz      2f
    mov     edi, [xfd]
    mov     rsi, r8
    OS      SYS_write
    test    rax, rax
    jle     x_gone
    add     r8, rax
    jmp     1b
2:  lea     r15, [outbuf]
    ret

// Startup only: flush and wait for the reply to the last request.
// rax = reply, or 0 if that request failed. Counts errors on the way.
x_reply:
    push    rbx
    call    flush
.Lread_packet:
    lea     rbx, [inbuf]
    mov     rdi, rbx
    mov     esi, 32
    call    read_full
    cmp     byte ptr [rbx], 1
    ja      .Lread_packet
    je      1f
    inc     dword ptr [n_errors]
    movzx   eax, word ptr [rbx + 2]
    cmp     ax, word ptr [seq]
    jne     .Lread_packet
    xor     eax, eax
    pop     rbx
    ret
1:  mov     esi, [rbx + 4]
    shl     rsi, 2
    cmp     rsi, IN_SIZE - 32
    ja      x_gone
    lea     rdi, [rbx + 32]
    call    read_full
    mov     rax, rbx
    pop     rbx
    ret

// ---- extensions, atoms, keyboard, monitors -----------------------------
// rdi = extension name, esi = length. eax = major opcode or 0, edx = first event.
query_extension:
    mov     ecx, esi
    mov     [r15 + 4], esi
    lea     eax, [esi + 11]
    shr     eax, 2
    mov     r8d, eax
    shl     eax, 16
    or      eax, 98
    mov     [r15], eax
    mov     rsi, rdi
    lea     rdi, [r15 + 8]
    rep movsb
    lea     r15, [r15 + r8 * 4]
    inc     dword ptr [seq]
    call    x_reply
    movzx   edx, byte ptr [rax + 10]
    movzx   ecx, byte ptr [rax + 8]
    movzx   eax, byte ptr [rax + 9]
    neg     ecx                         // absent extensions report present = 0
    and     eax, ecx
    ret

x_setup:
    push    rbx
    push    r12
    push    r13
    lea     rdi, [ext_render]
    mov     esi, 6
    call    query_extension
    test    eax, eax
    lea     rsi, [msg_render]
    mov     edx, offset msg_render_len
    jz      die
    mov     [op_render], al
    lea     rdi, [ext_xtest]
    mov     esi, 5
    call    query_extension
    mov     [op_xtest], al              // 0 only turns automatic paste off
    lea     rdi, [ext_randr]
    mov     esi, 5
    call    query_extension
    mov     [op_randr], al
    mov     [ev_randr], dl

    XREQ    op_render, 0, 3             // QueryVersion 0.11
    mov     dword ptr [r15 + 4], 0
    mov     dword ptr [r15 + 8], 11
    SENT    3
    call    x_reply
    XREQ    op_render, 1, 1             // QueryPictFormats
    SENT    1
    call    x_reply
    mov     ecx, [rax + 8]
    lea     rsi, [rax + 32]
1:  dec     ecx
    js      3f
    mov     eax, [rsi]
    movzx   edx, byte ptr [rsi + 5]     // depth
    movzx   edi, word ptr [rsi + 8]     // red shift
    movzx   r9d, word ptr [rsi + 20]    // alpha shift
    movzx   r8d, word ptr [rsi + 22]    // alpha mask
    cmp     edx, 8
    jne     2f
    cmp     r8d, 0xff
    jne     4f
    mov     [fmt_a8], eax
    jmp     4f
2:  cmp     edi, 16                     // red in the third byte: xRGB order
    jne     4f
    cmp     edx, 24
    jne     2f
    test    r8d, r8d
    jnz     4f
    mov     [fmt_rgb24], eax
    jmp     4f
2:  cmp     edx, 32
    jne     4f
    cmp     r8d, 0xff
    jne     4f
    cmp     r9d, 24
    jne     4f
    mov     [fmt_argb32], eax
4:  add     rsi, 28
    jmp     1b
3:
    lea     rbx, [atom_names]           // counted strings, ends with 0
    lea     r12, [atoms]
1:  movzx   ecx, byte ptr [rbx]
    test    ecx, ecx
    jz      2f
    lea     rsi, [rbx + 1]
    lea     rbx, [rsi + rcx]
    mov     [r15 + 4], ecx
    lea     eax, [ecx + 11]
    shr     eax, 2
    mov     r8d, eax
    shl     eax, 16
    or      eax, 16                     // InternAtom
    mov     [r15], eax
    lea     rdi, [r15 + 8]
    rep movsb
    lea     r15, [r15 + r8 * 4]
    inc     dword ptr [seq]
    call    x_reply
    mov     eax, [rax + 8]
    mov     [r12], eax
    add     r12, 4
    jmp     1b
2:
    call    request_keymap
    call    x_reply
    mov     rdi, rax
    call    parse_keymap                // also grabs the shortcuts
    REQ     43, 0, 1                    // GetInputFocus, to collect grab errors
    SENT    1
    call    x_reply
    cmp     dword ptr [n_errors], 0
    lea     rsi, [msg_taken]
    mov     edx, offset msg_taken_len
    jne     die
    mov     ecx, [n_keys]
1:  cmp     byte ptr [key_code + rcx - 1], 0
    lea     rsi, [msg_no_key]
    mov     edx, offset msg_no_key_len
    je      die
    dec     ecx
    jnz     1b

    cmp     byte ptr [op_randr], 0
    je      1f
    XREQ    op_randr, 0, 3              // QueryVersion 1.5
    mov     dword ptr [r15 + 4], 1
    mov     dword ptr [r15 + 8], 5
    SENT    3
    call    x_reply
    XREQ    op_randr, 4, 3              // SelectInput: ScreenChangeNotify
    mov     eax, [root]
    mov     [r15 + 4], eax
    mov     dword ptr [r15 + 8], 1
    SENT    3
    call    request_monitors
    call    x_reply
    test    rax, rax
    jz      1f
    mov     rdi, rax
    call    parse_monitors
1:  pop     r13
    pop     r12
    pop     rbx
    ret

request_monitors:
    XREQ    op_randr, 42, 3             // GetMonitors, active only
    mov     eax, [root]
    mov     [r15 + 4], eax
    mov     dword ptr [r15 + 8], 1
    SENT    3
    mov     eax, [seq]
    mov     [seq_monitors], eax
    ret

// rdi = reply
parse_monitors:
    mov     ecx, [rdi + 12]
    test    ecx, ecx
    jz      3f
    cmp     ecx, MAX_MONS
    jbe     1f
    mov     ecx, MAX_MONS
1:  mov     [n_mons], ecx
    add     rdi, 32
    lea     rsi, [mons]
2:  movsx   eax, word ptr [rdi + 8]
    mov     [rsi], eax
    movsx   eax, word ptr [rdi + 10]
    mov     [rsi + 4], eax
    movzx   eax, word ptr [rdi + 12]
    mov     [rsi + 8], eax
    movzx   eax, word ptr [rdi + 14]
    mov     [rsi + 12], eax
    movzx   eax, word ptr [rdi + 6]     // skip the output list
    lea     rdi, [rdi + rax * 4 + 24]
    add     rsi, 16
    dec     ecx
    jnz     2b
3:  ret

request_keymap:
    REQ     101, 0, 2                   // GetKeyboardMapping, keycodes 8 to 255
    mov     dword ptr [r15 + 4], 8 | (248 << 8)
    SENT    2
    mov     eax, [seq]
    mov     [seq_keymap], eax
    ret

// rdi = reply. Fills `keymap` and moves the shortcut grabs if keycodes changed.
// Search needs Latin letters. Take them from the first layout, else from the
// second, else (say, Cyrillic only) name the letter keys as on a US keyboard.
parse_keymap:
    push    rbx
    push    r12
    push    r13
    movzx   ecx, byte ptr [rdi + 1]     // keysyms per keycode
    add     rdi, 32
    xor     r9d, r9d                    // which keysym of each key to use
1:  cmp     r9d, ecx
    jae     3f
    lea     rsi, [rdi + r9 * 4]
    mov     r8d, 248
2:  cmp     dword ptr [rsi], 'a'
    je      4f
    lea     rsi, [rsi + rcx * 4]
    dec     r8d
    jnz     2b
    add     r9d, 2                      // keysyms 2 and 3 are the second layout
    cmp     r9d, 4
    jb      1b
3:  mov     r9d, -1
4:  mov     dword ptr [kc_ctrl], 0
    mov     dword ptr [kc_v], 0
    mov     r8d, 8
1:  mov     eax, [rdi]
    xor     edx, edx
    cmp     ecx, 2
    jb      2f
    mov     edx, [rdi + 4]
    cmp     r9d, 2
    jne     2f
    cmp     dword ptr [rdi + 8], 0      // keys without a second layout
    je      2f
    mov     eax, [rdi + 8]
    mov     edx, [rdi + 12]
2:  test    r9d, r9d
    jns     2f
    lea     esi, [r8d - 24]
    cmp     esi, offset us_letters_len
    jae     2f
    movzx   esi, byte ptr [us_letters + rsi]
    test    esi, esi
    jz      2f
    mov     eax, esi
    lea     edx, [esi - 0x20]           // upper case
2:  mov     [keymap + r8 * 8], eax
    mov     [keymap + r8 * 8 + 4], edx
    cmp     eax, 0xffe3                 // Control_L
    jne     2f
    cmp     dword ptr [kc_ctrl], 0
    jne     2f
    mov     [kc_ctrl], r8d
2:  cmp     eax, 'v'
    jne     2f
    cmp     dword ptr [kc_v], 0
    jne     2f
    mov     [kc_v], r8d
2:  lea     rdi, [rdi + rcx * 4]
    inc     r8d
    cmp     r8d, 256
    jb      1b

    xor     ebx, ebx
.Lgrab_next:
    cmp     ebx, [n_keys]
    jae     .Lgrab_done
    mov     eax, [key_sym + rbx * 4]
    mov     r12d, 8
1:  cmp     [keymap + r12 * 8], eax
    je      2f
    inc     r12d
    cmp     r12d, 256
    jb      1b
    xor     r12d, r12d                  // key not on this layout
2:  movzx   r13d, byte ptr [key_code + rbx]
    cmp     r12d, r13d
    je      .Lgrab_skip
    mov     [key_code + rbx], r12b
    test    r13d, r13d
    jz      3f
    mov     edi, 34                     // UngrabKey the old keycode
    mov     esi, r13d
    call    grab_locks
3:  test    r12d, r12d
    jz      .Lgrab_skip
    mov     edi, 33                     // GrabKey
    mov     esi, r12d
    call    grab_locks
.Lgrab_skip:
    inc     ebx
    jmp     .Lgrab_next
.Lgrab_done:
    pop     r13
    pop     r12
    pop     rbx
    ret

// Grab or ungrab shortcut ebx with every Caps Lock and Num Lock combination.
// edi = 33 GrabKey or 34 UngrabKey, esi = keycode
grab_locks:
    xor     r8d, r8d
1:  movzx   ecx, byte ptr [key_mods + rbx]
    or      cl, [lock_masks + r8]
    mov     edx, [root]
    mov     [r15 + 4], edx
    cmp     edi, 33
    jne     2f
    mov     dword ptr [r15], 33 | (4 << 16) // owner-events off
    mov     [r15 + 8], cx
    mov     eax, esi
    or      eax, 0x010100               // both modes asynchronous
    mov     [r15 + 10], eax
    mov     word ptr [r15 + 14], 0
    SENT    4
    jmp     3f
2:  mov     eax, esi
    shl     eax, 8
    or      eax, 34 | (3 << 16)
    mov     [r15], eax
    mov     [r15 + 8], ecx
    SENT    3
3:  inc     r8d
    cmp     r8d, 4
    jb      1b
    ret

// ---- window, pixmaps, glyphs -------------------------------------------
create_window:
    push    rbx
    push    r12
    REQ     1, 24, 11                   // CreateWindow
    XID     eax, R_WIN
    mov     [r15 + 4], eax
    mov     eax, [root]
    mov     [r15 + 8], eax
    mov     dword ptr [r15 + 12], 0
    mov     dword ptr [r15 + 16], WIN_W | (WIN_H << 16)
    mov     dword ptr [r15 + 20], 1 << 16 // no border, InputOutput
    mov     dword ptr [r15 + 24], 0
    mov     dword ptr [r15 + 28], 0xa01 // background, override-redirect, events
    mov     dword ptr [r15 + 32], 0     // no background: never flashes empty
    mov     dword ptr [r15 + 36], 1
    mov     dword ptr [r15 + 40], 0x8000 // Exposure
    SENT    11

    // Utility windows are the one override-redirect type KWin does not fade in.
    mov     edi, [atom_window_type]
    mov     esi, 4                      // ATOM
    mov     edx, 32
    lea     rcx, [atom_utility]
    mov     r8d, 1
    XID     r9d, R_WIN
    call    change_property
    mov     edi, 67                     // WM_CLASS
    mov     esi, 31                     // STRING
    mov     edx, 8
    lea     rcx, [wm_class]
    mov     r8d, 16
    XID     r9d, R_WIN
    call    change_property
    mov     edi, 39                     // WM_NAME
    mov     esi, 31
    mov     edx, 8
    lea     rcx, [wm_class + 10]
    mov     r8d, 5
    XID     r9d, R_WIN
    call    change_property

    REQ     53, 24, 4                   // CreatePixmap: back buffer
    XID     eax, R_BACK
    mov     [r15 + 4], eax
    mov     eax, [root]
    mov     [r15 + 8], eax
    mov     dword ptr [r15 + 12], WIN_W | (WIN_H << 16)
    SENT    4
    REQ     53, 32, 4                   // CreatePixmap: 64 emojis per row
    XID     eax, R_ATLAS
    mov     [r15 + 4], eax
    mov     eax, [root]
    mov     [r15 + 8], eax
    mov     dword ptr [r15 + 12], (64 * EMOJI_W) | ((((N_EMOJI + 63) / 64) * EMOJI_H) << 16)
    SENT    4

    XID     edi, R_GC
    XID     esi, R_WIN
    call    create_gc
    XID     edi, R_GC32
    XID     esi, R_ATLAS
    call    create_gc
    XID     edi, R_PBACK
    XID     esi, R_BACK
    mov     edx, [fmt_rgb24]
    call    create_picture
    XID     edi, R_PATLAS
    XID     esi, R_ATLAS
    mov     edx, [fmt_argb32]
    call    create_picture

    xor     ebx, ebx
1:  XREQ    op_render, 33, 4            // CreateSolidFill per palette colour
    XID     eax, R_COLOUR
    add     eax, ebx
    mov     [r15 + 4], eax
    mov     rax, [pal]
    mov     rax, [rax + rbx * 8]
    mov     [r15 + 8], rax
    SENT    4
    inc     ebx
    cmp     ebx, N_COLOURS
    jb      1b

    xor     ebx, ebx
1:  XREQ    op_render, 17, 3            // CreateGlyphSet per font
    XID     eax, R_FONT
    add     eax, ebx
    mov     [r15 + 4], eax
    mov     r12d, eax
    mov     eax, [fmt_a8]
    mov     [r15 + 8], eax
    SENT    3
    mov     rsi, [fonts + rbx * 8]
    mov     rcx, [fonts + rbx * 8 + 8]
    sub     rcx, rsi
    lea     eax, [ecx + 8]
    shr     eax, 2
    shl     eax, 16
    movzx   edx, byte ptr [op_render]
    or      eax, edx
    or      eax, 20 << 8                // AddGlyphs
    mov     [r15], eax
    mov     [r15 + 4], r12d
    lea     rdi, [r15 + 8]
    rep movsb
    mov     r15, rdi
    inc     dword ptr [seq]
    call    flush
    inc     ebx
    cmp     ebx, N_FONTS
    jb      1b
    pop     r12
    pop     rbx
    ret

// edi = id, esi = drawable
create_gc:
    REQ     55, 0, 5
    mov     [r15 + 4], edi
    mov     [r15 + 8], esi
    mov     dword ptr [r15 + 12], 0x10000 // graphics-exposures off
    mov     dword ptr [r15 + 16], 0
    SENT    5
    ret

// edi = id, esi = drawable, edx = format
create_picture:
    XREQ    op_render, 4, 5
    mov     [r15 + 4], edi
    mov     [r15 + 8], esi
    mov     [r15 + 12], edx
    mov     dword ptr [r15 + 16], 0
    SENT    5
    ret

// edi = property, esi = type, edx = format, rcx = data, r8d = items, r9d = window
change_property:
    mov     [r15 + 4], r9d
    mov     [r15 + 8], edi
    mov     [r15 + 12], esi
    mov     [r15 + 16], edx
    mov     [r15 + 20], r8d
    mov     rsi, rcx
    mov     ecx, r8d
    imul    ecx, edx
    shr     ecx, 3
    lea     eax, [ecx + 27]
    shr     eax, 2
    lea     r8, [r15 + rax * 4]
    shl     eax, 16
    or      eax, 18                     // ChangeProperty, replace
    mov     [r15], eax
    lea     rdi, [r15 + 24]
    rep movsb
    mov     r15, r8
    inc     dword ptr [seq]
    ret

// edi = emoji. eax = its picture and string slot in the current skin tone.
slot_of:
    mov     eax, edi
    mov     ecx, [tone]
    test    ecx, ecx
    jz      1f
    movzx   edx, word ptr [tone_base + rdi * 2]
    cmp     edx, 0xffff
    je      1f
    lea     eax, [edx + ecx - 1]
1:  ret

upload_atlas:
    push    rbx
    xor     ebx, ebx
1:  mov     edi, ebx
    call    slot_of
    imul    rsi, rax, EMOJI_BYTES
    lea     rsi, [pixels + rsi]
    REQ     72, 2, ((24 + EMOJI_BYTES) / 4) // PutImage, ZPixmap
    XID     eax, R_ATLAS
    mov     [r15 + 4], eax
    XID     eax, R_GC32
    mov     [r15 + 8], eax
    mov     dword ptr [r15 + 12], EMOJI_W | (EMOJI_H << 16)
    mov     edi, ebx
    call    atlas_xy
    mov     [r15 + 16], eax
    mov     dword ptr [r15 + 20], 32 << 8
    lea     rdi, [r15 + 24]
    mov     ecx, EMOJI_BYTES / 8
    rep movsq
    mov     r15, rdi
    inc     dword ptr [seq]
    call    room
    inc     ebx
    cmp     ebx, N_EMOJI
    jb      1b
    call    flush
    // The server has the pictures now. Give the file's pages back.
    lea     rdi, [pixels]
    lea     rsi, [pixels_end]
    sub     rsi, rdi
    mov     edx, 4                      // MADV_DONTNEED
    OS      SYS_madvise
    pop     rbx
    ret

// edi = emoji. eax = packed x, y in the atlas. Keeps rsi.
atlas_xy:
    mov     eax, edi
    and     eax, 63
    imul    eax, eax, EMOJI_W
    shr     edi, 6
    imul    edi, edi, EMOJI_H
    shl     edi, 16
    or      eax, edi
    ret

// ========================================================================
// Event loop
main_loop:
    call    flush
    mov     al, [visible]
    or      al, [ungrab_due]
    mov     edx, IDLE_MS
    jnz     1f
    cmp     byte ptr [state_dirty], 0
    je      .Lread
    mov     edx, SAVE_MS
1:  mov     eax, [xfd]
    mov     [pollfd], eax
    mov     dword ptr [pollfd + 4], 1   // POLLIN
    lea     rdi, [pollfd]
    mov     esi, 1
    push    rdx
    OS      SYS_poll
    pop     rdx
    test    eax, eax
    jnz     .Lread
    cmp     edx, SAVE_MS
    je      1f
    call    hide
    jmp     main_loop
1:  mov     byte ptr [state_dirty], 0
    call    save_state
    jmp     main_loop
.Lread:
    mov     edi, [xfd]
    mov     eax, [in_len]
    lea     rsi, [inbuf + rax]
    mov     edx, IN_SIZE
    sub     edx, eax
    OS      SYS_read
    test    eax, eax
    jle     x_gone
    add     [in_len], eax

    lea     rbx, [inbuf]
.Lpacket:
    mov     r12d, [in_len]
    lea     rax, [inbuf]
    add     r12, rax                    // end of data
    lea     rax, [rbx + 32]
    cmp     rax, r12
    ja      .Lbatch_done
    mov     ebp, 32
    cmp     byte ptr [rbx], 1
    jne     1f
    mov     eax, [rbx + 4]
    lea     rbp, [rax * 4 + 32]
    cmp     rbp, IN_SIZE
    ja      x_gone
    lea     rax, [rbx + rbp]
    cmp     rax, r12
    ja      .Lbatch_done
1:  call    dispatch
    add     rbx, rbp
    jmp     .Lpacket

.Lbatch_done:                           // keep a partial packet for next time
    mov     rcx, r12
    sub     rcx, rbx
    mov     [in_len], ecx
    mov     rsi, rbx
    lea     rdi, [inbuf]
    rep movsb
    cmp     byte ptr [dirty], 0
    je      1f
    mov     byte ptr [dirty], 0
    call    draw
    cmp     byte ptr [visible], 0
    je      1f
    call    present
1:  jmp     main_loop

// rbx = packet
dispatch:
    movzx   eax, byte ptr [rbx]
    and     eax, 0x7f
    cmp     eax, 1
    jb      on_error
    je      on_reply
    cmp     eax, 2
    je      on_key
    cmp     eax, 3
    je      on_key_release
    cmp     eax, 4
    je      on_button
    cmp     eax, 5
    je      on_button_release
    cmp     eax, 6
    je      on_motion
    cmp     eax, 12
    je      on_expose
    cmp     eax, 30
    je      on_selection_request
    cmp     eax, 34
    je      on_mapping
    cmp     byte ptr [op_randr], 0
    je      1f
    cmp     al, [ev_randr]
    je      request_monitors
1:  ret

on_error:
    // Expected when a clipboard client vanishes mid-request. Log and carry on.
    movzx   eax, byte ptr [rbx + 1]
    lea     rdi, [msg_error_code]
    call    put3
    movzx   eax, byte ptr [rbx + 10]
    lea     rdi, [msg_error_op]
    call    put3
    lea     rsi, [msg_error]
    mov     edx, offset msg_error_len
    jmp     warn

// Write eax as three digits at rdi.
put3:
    mov     ecx, 10
    xor     edx, edx
    div     ecx
    add     dl, '0'
    mov     [rdi + 2], dl
    xor     edx, edx
    div     ecx
    add     dl, '0'
    mov     [rdi + 1], dl
    add     al, '0'
    mov     [rdi], al
    ret

on_reply:
    mov     eax, [seq]                  // widen the 16-bit sequence number
    mov     ecx, eax
    sub     cx, [rbx + 2]
    movzx   ecx, cx
    sub     eax, ecx
    mov     rdi, rbx
    cmp     eax, [seq_monitors]
    je      parse_monitors
    cmp     eax, [seq_keymap]
    je      parse_keymap
    cmp     eax, [seq_grab]
    jne     1f
    cmp     byte ptr [rbx + 1], 0       // no keyboard: nobody could close us
    jne     hide
1:  ret

on_mapping:
    cmp     byte ptr [rbx + 4], 1       // MappingKeyboard
    je      request_keymap
    ret

on_expose:
    cmp     word ptr [rbx + 16], 0
    je      present
    ret

// ---- show and hide -----------------------------------------------------
// rbx = the KeyPress, which carries the pointer position
show:
    movsx   esi, word ptr [rbx + 20]
    movsx   edi, word ptr [rbx + 22]
    lea     r8, [mons]
    mov     ecx, [n_mons]
1:  mov     eax, esi
    sub     eax, [r8]
    cmp     eax, [r8 + 8]
    jae     2f
    mov     eax, edi
    sub     eax, [r8 + 4]
    cmp     eax, [r8 + 12]
    jb      3f
2:  add     r8, 16
    dec     ecx
    jnz     1b
    lea     r8, [mons]
3:
    REQ     12, 0, 6                    // ConfigureWindow: x, y, on top
    XID     eax, R_WIN
    mov     [r15 + 4], eax
    mov     dword ptr [r15 + 8], 0x43
    mov     eax, [r8 + 8]
    sub     eax, WIN_W
    sar     eax, 1
    add     eax, [r8]
    mov     [r15 + 12], eax
    mov     eax, [r8 + 12]
    sub     eax, WIN_H
    sar     eax, 1
    add     eax, [r8 + 4]
    mov     [r15 + 16], eax
    mov     dword ptr [r15 + 20], 0
    SENT    6
    REQ     8, 0, 2                     // MapWindow
    XID     eax, R_WIN
    mov     [r15 + 4], eax
    SENT    2
    call    present
    REQ     31, 0, 4                    // GrabKeyboard
    XID     eax, R_WIN
    mov     [r15 + 4], eax
    mov     dword ptr [r15 + 8], 0
    mov     dword ptr [r15 + 12], 0x0101
    SENT    4
    mov     eax, [seq]
    mov     [seq_grab], eax
    REQ     26, 0, 6                    // GrabPointer, to notice clicks outside
    XID     eax, R_WIN
    mov     [r15 + 4], eax
    mov     dword ptr [r15 + 8], 0x0101004c // press, release, motion
    mov     dword ptr [r15 + 12], 0
    mov     dword ptr [r15 + 16], 0
    mov     dword ptr [r15 + 20], 0
    SENT    6
    mov     byte ptr [visible], 1
    mov     byte ptr [ungrab_due], 0
    mov     dword ptr [press_hit], -1
    jmp     flush

present:
    REQ     62, 0, 7                    // CopyArea back -> window
    XID     eax, R_BACK
    mov     [r15 + 4], eax
    XID     eax, R_WIN
    mov     [r15 + 8], eax
    XID     eax, R_GC
    mov     [r15 + 12], eax
    mov     dword ptr [r15 + 16], 0
    mov     dword ptr [r15 + 20], 0
    mov     dword ptr [r15 + 24], WIN_W | (WIN_H << 16)
    SENT    7
    ret

// Unmap, release the grabs, then draw the picture the next open will show.
hide:
    call    unmap
    call    ungrab_keyboard
    jmp     reset_view

// Same, but the shortcut that asked for it is still held down. Letting go of
// the keyboard now would let its auto-repeat open the picker again.
hide_until_release:
    call    unmap
    mov     byte ptr [ungrab_due], 1
    jmp     reset_view

unmap:
    REQ     10, 0, 2                    // UnmapWindow
    XID     eax, R_WIN
    mov     [r15 + 4], eax
    SENT    2
    REQ     27, 0, 2                    // UngrabPointer
    mov     dword ptr [r15 + 4], 0
    SENT    2
    mov     byte ptr [visible], 0
    mov     dword ptr [seq_grab], 0
    ret

ungrab_keyboard:
    REQ     32, 0, 2                    // UngrabKeyboard
    mov     dword ptr [r15 + 4], 0
    SENT    2
    mov     byte ptr [ungrab_due], 0
    ret

reset_view:
    mov     dword ptr [query_len], 0
    mov     dword ptr [n_append], 0
    mov     dword ptr [append_len], 0
    jmp     rebuild

// ---- keyboard ----------------------------------------------------------
on_key_release:
    movzx   eax, byte ptr [rbx + 1]
    cmp     eax, [held_key]
    jne     1f
    mov     eax, [rbx + 4]
    mov     [held_time], eax
    cmp     byte ptr [ungrab_due], 0
    jne     ungrab_keyboard
1:  ret

on_key:
    movzx   ecx, byte ptr [rbx + 1]     // keycode
    movzx   edx, word ptr [rbx + 28]    // modifiers
    cmp     ecx, [held_key]
    jne     1f
    mov     eax, [rbx + 4]
    sub     eax, [held_time]
    cmp     eax, REPEAT_MS
    jb      .Lkey_done                  // the shortcut is still held down
    mov     dword ptr [held_key], 0
1:  xor     r8d, r8d
2:  cmp     r8d, [n_keys]
    jae     3f
    mov     eax, edx
    and     eax, M_ALL
    cmp     al, [key_mods + r8]
    jne     4f
    cmp     cl, [key_code + r8]
    je      .Lshortcut
4:  inc     r8d
    jmp     2b
.Lshortcut:
    mov     [held_key], ecx
    mov     eax, [rbx + 4]
    sub     eax, 1000
    mov     [held_time], eax
    cmp     byte ptr [visible], 0
    je      show
    jmp     hide_until_release
.Lkey_done:
    ret

3:  cmp     byte ptr [visible], 0
    je      .Lkey_done
    mov     eax, [keymap + rcx * 8]
    cmp     eax, 0xff1b                 // Escape
    je      hide
    cmp     eax, 0xff0d                 // Return
    je      .Lenter
    cmp     eax, 0xff8d                 // KP_Enter
    je      .Lenter
    cmp     eax, 0xff51                 // Left
    je      .Lleft
    cmp     eax, 0xff52                 // Up
    je      .Lup
    cmp     eax, 0xff53                 // Right
    je      .Lright
    cmp     eax, 0xff54                 // Down
    je      .Ldown
    cmp     eax, 0xff55                 // Page Up
    je      .Lpage_up
    cmp     eax, 0xff56                 // Page Down
    je      .Lpage_down
    cmp     eax, 0xff09                 // Tab
    je      .Ltab
    cmp     eax, 0xff08                 // BackSpace
    je      .Lbackspace
    test    edx, M_CTRL
    jnz     .Lctrl_key
    test    edx, M_ALT | M_SUPER
    jnz     .Lkey_done
    test    edx, M_SHIFT
    jz      1f
    mov     eax, [keymap + rcx * 8 + 4]
1:  lea     ecx, [eax - 0x20]           // printable ASCII only
    cmp     ecx, 0x7e - 0x20
    ja      .Lkey_done
    mov     ecx, [query_len]
    cmp     ecx, MAX_QUERY
    jae     .Lkey_done
    cmp     eax, 0x20
    jne     1f
    test    ecx, ecx
    jz      .Lkey_done                  // no leading space
1:  mov     [query + rcx], al
    inc     dword ptr [query_len]
    jmp     rebuild

.Lctrl_key:
    cmp     eax, 'u'
    je      .Lclear
    sub     eax, '0'
    cmp     eax, 5
    ja      .Lkey_done
    cmp     eax, [tone]
    je      .Lkey_done
    mov     [tone], eax
    mov     byte ptr [state_dirty], 1
    mov     byte ptr [dirty], 1
    jmp     upload_atlas

.Lbackspace:
    cmp     dword ptr [query_len], 0
    je      .Lkey_done
    test    edx, M_CTRL
    jnz     .Lclear
    dec     dword ptr [query_len]
    jmp     rebuild
.Lclear:
    mov     dword ptr [query_len], 0
    jmp     rebuild

.Lenter:
    mov     edi, [sel]
    test    edx, M_SHIFT
    jnz     append_emoji
    jmp     select_emoji

.Lleft:
    mov     edi, [sel]
    dec     edi
    jns     select_index
    ret
.Lright:
    mov     edi, [sel]
    inc     edi
    jmp     select_index
.Lup:
    mov     edi, -1
    jmp     move_vertical
.Ldown:
    mov     edi, 1
    jmp     move_vertical
.Lpage_up:
    mov     edi, -1
    jmp     1f
.Lpage_down:
    mov     edi, 1
1:  push    r12
    push    r13
    mov     r12d, edi
    mov     r13d, PAGE_ROWS
2:  mov     edi, r12d
    call    move_vertical
    dec     r13d
    jnz     2b
    pop     r13
    pop     r12
    ret
.Ltab:
    test    edx, M_SHIFT
    mov     eax, 1
    mov     ecx, N_CATS - 1
    cmovnz  eax, ecx
    push    rax
    xor     eax, eax
    cmp     dword ptr [query_len], 0
    jne     1f
    call    active_category
1:  pop     rcx
    add     eax, ecx
    xor     edx, edx
    mov     ecx, N_CATS
    div     ecx
    mov     edi, edx
    jmp     jump_to_category

// edi = emoji index. Ignores anything out of range.
select_index:
    cmp     edi, [n_disp]
    jae     1f
    mov     [sel], edi
    mov     dword ptr [hover], -1
    mov     byte ptr [dirty], 1
    jmp     reveal
1:  ret

// edi = -1 or 1. Titles are skipped, the column is kept where possible.
move_vertical:
    mov     r8d, edi
    mov     edi, [sel]
    cmp     edi, [n_disp]
    jae     3f
    call    row_of
    movzx   ecx, word ptr [rows + rax * 8]
    mov     esi, [sel]
    sub     esi, ecx                    // column
1:  add     eax, r8d
    cmp     eax, [n_rows]
    jae     3f
    cmp     byte ptr [rows + rax * 8 + 3], ROW_EMOJI
    jne     1b
    movzx   ecx, byte ptr [rows + rax * 8 + 2]
    dec     ecx
    cmp     esi, ecx
    cmova   esi, ecx
    movzx   edi, word ptr [rows + rax * 8]
    add     edi, esi
    jmp     select_index
3:  ret

// Scroll the selected row into view.
reveal:
    mov     edi, [sel]
    call    row_of
    mov     ecx, [rows + rax * 8 + 4]
    xor     edx, edx
    cmp     eax, 1                      // show the first title along with row 1
    cmove   ecx, edx
    mov     edx, [scroll]
    cmp     ecx, edx
    cmovb   edx, ecx
    mov     ecx, [rows + rax * 8 + 4]
    sub     ecx, VIEW_H - ROW_H
    cmp     ecx, edx
    cmovg   edx, ecx
    mov     [scroll], edx
    ret

// edi = emoji index. eax = its row.
row_of:
    xor     eax, eax
1:  cmp     byte ptr [rows + rax * 8 + 3], ROW_EMOJI
    jne     2f
    movzx   ecx, word ptr [rows + rax * 8]
    movzx   edx, byte ptr [rows + rax * 8 + 2]
    add     edx, ecx
    cmp     edi, edx
    jb      3f
2:  inc     eax
    cmp     eax, [n_rows]
    jb      1b
    xor     eax, eax
3:  ret

// eax = category at the top of the view
active_category:
    mov     edx, [scroll]
    add     edx, ROW_H / 2
    mov     eax, N_CATS - 1
1:  movzx   ecx, word ptr [cat_row + rax * 2]
    cmp     [rows + rcx * 8 + 4], edx
    jbe     2f
    dec     eax
    jnz     1b
2:  ret

// edi = category
jump_to_category:
    push    rbx
    mov     ebx, edi
    cmp     dword ptr [query_len], 0
    je      1f
    mov     dword ptr [query_len], 0
    call    rebuild
1:  movzx   ecx, word ptr [cat_row + rbx * 2]
    mov     edi, [rows + rcx * 8 + 4]
    cmp     byte ptr [rows + rcx * 8 + 11], ROW_EMOJI
    jne     2f
    movzx   eax, word ptr [rows + rcx * 8 + 8]
    mov     [sel], eax
2:  mov     dword ptr [hover], -1
    pop     rbx
    // fall through

// edi = wanted scroll offset
scroll_to:
    mov     eax, [total_h]
    sub     eax, VIEW_H
    xor     ecx, ecx
    test    eax, eax
    cmovs   eax, ecx
    cmp     edi, eax
    cmovg   edi, eax
    test    edi, edi
    cmovs   edi, ecx
    mov     [scroll], edi
    mov     byte ptr [dirty], 1
    ret

// ---- pointer -----------------------------------------------------------
// rbx = pointer event. eax = emoji index, HIT_NAV + category, or below.
#define HIT_NONE    -1
#define HIT_OUTSIDE -2
#define HIT_NAV     0x10000
hit_test:
    movsx   edi, word ptr [rbx + 24]
    movsx   esi, word ptr [rbx + 26]
    mov     eax, HIT_OUTSIDE
    cmp     edi, WIN_W
    jae     9f
    cmp     esi, WIN_H
    jae     9f
    mov     eax, esi
    sub     eax, VIEW_Y
    cmp     eax, VIEW_H
    jb      .Lhit_grid
    sub     esi, NAV_Y
    cmp     esi, NAV_SIZE
    jae     8f
    lea     eax, [edi - NAV_X]
    cmp     eax, NAV_DX * N_CATS
    jae     8f
    xor     edx, edx
    mov     ecx, NAV_DX
    div     ecx
    or      eax, HIT_NAV
    ret
.Lhit_grid:
    add     eax, [scroll]
    mov     esi, eax
    lea     eax, [edi - GRID_X]
    cmp     eax, CELL_W * COLS
    jae     8f
    xor     edx, edx
    mov     ecx, CELL_W
    div     ecx                         // eax = column
    xor     ecx, ecx
1:  cmp     ecx, [n_rows]
    jae     8f
    cmp     byte ptr [rows + rcx * 8 + 3], ROW_EMOJI
    jne     2f
    mov     edx, esi
    sub     edx, [rows + rcx * 8 + 4]
    cmp     edx, ROW_H
    jae     2f
    cmp     al, [rows + rcx * 8 + 2]
    jae     8f
    movzx   edx, word ptr [rows + rcx * 8]
    add     eax, edx
    ret
2:  inc     ecx
    jmp     1b
8:  mov     eax, HIT_NONE
9:  ret

on_motion:
    cmp     byte ptr [visible], 0
    je      1f
    call    hit_test
    cmp     eax, HIT_NAV
    jb      2f
    mov     eax, HIT_NONE
2:  cmp     eax, [hover]
    je      1f
    mov     [hover], eax
    mov     byte ptr [dirty], 1
1:  ret

on_button:
    cmp     byte ptr [visible], 0
    je      1f
    movzx   eax, byte ptr [rbx + 1]
    cmp     eax, 4
    je      .Lwheel_up
    cmp     eax, 5
    je      .Lwheel_down
    ja      1f
    call    hit_test
    mov     [press_hit], eax
1:  ret
.Lwheel_up:
    mov     edi, [scroll]
    sub     edi, WHEEL_STEP
    jmp     1f
.Lwheel_down:
    mov     edi, [scroll]
    add     edi, WHEEL_STEP
1:  call    scroll_to
    mov     dword ptr [hover], -2       // recompute under the resting pointer
    jmp     on_motion

// Act on release, so that no stray release reaches the window underneath.
on_button_release:
    cmp     byte ptr [visible], 0
    je      9f
    movzx   ecx, byte ptr [rbx + 1]
    cmp     ecx, 3
    ja      9f
    call    hit_test
    mov     edi, [press_hit]
    mov     dword ptr [press_hit], HIT_NONE
    cmp     eax, edi
    jne     9f
    cmp     eax, HIT_NONE
    je      9f
    cmp     eax, HIT_OUTSIDE
    je      hide
    movzx   ecx, byte ptr [rbx + 1]
    test    edi, HIT_NAV
    jz      1f
    and     edi, HIT_NAV - 1
    jmp     jump_to_category
1:  cmp     ecx, 2
    je      9f
    ja      append_emoji
    test    byte ptr [rbx + 28], M_SHIFT
    jnz     append_emoji
    jmp     select_emoji
9:  ret

// ---- picking -----------------------------------------------------------
// edi = emoji index. Adds its text to the pending selection. CF set if refused.
add_text:
    cmp     edi, [n_disp]
    jae     1f
    movzx   edi, word ptr [disp + rdi * 2]
    mov     eax, [n_append]
    cmp     eax, MAX_APPEND
    ja      1f
    mov     [append + rax * 2], di
    inc     dword ptr [n_append]
    push    rdi
    call    slot_of
    mov     esi, [str_off + rax * 4]
    mov     ecx, [str_off + rax * 4 + 4]
    sub     ecx, esi
    lea     rsi, [str + rsi]
    mov     eax, [append_len]
    lea     rdi, [append_buf + rax]
    add     [append_len], ecx
    rep movsb
    // What gets pasted must outlive the picker, so it has its own buffer.
    mov     ecx, [append_len]
    mov     [clip_len], ecx
    lea     rsi, [append_buf]
    lea     rdi, [clip]
    rep movsb
    pop     rdi
    call    touch_recent
    REQ     22, 0, 4                    // SetSelectionOwner CLIPBOARD
    XID     eax, R_WIN
    mov     [r15 + 4], eax
    mov     eax, [atom_clipboard]
    mov     [r15 + 8], eax
    mov     eax, [rbx + 4]
    mov     [r15 + 12], eax
    SENT    4
    clc
    ret
1:  stc
    ret

append_emoji:
    cmp     dword ptr [n_append], MAX_APPEND
    jae     1f
    call    add_text
    mov     byte ptr [dirty], 1
1:  ret

select_emoji:
    call    add_text
    jc      1f
    call    unmap
    call    ungrab_keyboard
    cmp     byte ptr [op_xtest], 0
    je      2f
    // The other window never lost focus, so paste right away: Ctrl+V.
    mov     edi, 2
    mov     esi, [kc_ctrl]
    call    fake_key
    mov     edi, 2
    mov     esi, [kc_v]
    call    fake_key
    mov     edi, 3
    mov     esi, [kc_v]
    call    fake_key
    mov     edi, 3
    mov     esi, [kc_ctrl]
    call    fake_key
2:  call    flush
    jmp     reset_view
1:  ret

// edi = 2 press or 3 release, esi = keycode
fake_key:
    XREQ    op_xtest, 2, 9
    shl     esi, 8
    or      esi, edi
    mov     [r15 + 4], esi
    xor     eax, eax
    mov     [r15 + 8], rax
    mov     [r15 + 16], rax
    mov     [r15 + 24], rax
    mov     [r15 + 32], eax
    SENT    9
    ret

// edi = emoji. Moves it to the front of `recent` and counts the use.
touch_recent:
    inc     dword ptr [counts + rdi * 4]
    mov     byte ptr [state_dirty], 1
    xor     ecx, ecx
1:  cmp     ecx, [n_recent]
    jae     2f
    cmp     [recent + rcx * 2], di
    je      3f
    inc     ecx
    jmp     1b
2:  inc     dword ptr [n_recent]
3:  lea     rsi, [recent + rcx * 2 - 2] // shift the ones before it down by one
    lea     r8, [recent + rcx * 2]
    mov     eax, edi
    mov     rdi, r8
    std
    rep movsw
    cld
    mov     [recent], ax
    ret

// ---- clipboard ---------------------------------------------------------
on_selection_request:
    push    r12
    push    r13
    mov     r12d, [rbx + 24]            // property
    mov     r13d, [rbx + 20]            // target
    test    r12d, r12d
    cmovz   r12d, r13d                  // obsolete clients leave it empty
    mov     r9d, [rbx + 12]             // requestor
    mov     edi, r12d
    cmp     r13d, [atom_targets]
    jne     1f
    mov     esi, 4                      // ATOM
    mov     edx, 32
    lea     rcx, [atom_targets]
    mov     r8d, 4
    call    change_property
    jmp     3f
1:  cmp     r13d, [atom_utf8]
    je      2f
    cmp     r13d, [atom_plain_utf8]
    je      2f
    cmp     r13d, [atom_plain]
    je      2f
    xor     r12d, r12d                  // refuse
    jmp     3f
2:  mov     esi, r13d
    mov     edx, 8
    lea     rcx, [clip]
    mov     r8d, [clip_len]
    call    change_property
3:  REQ     25, 0, 11                   // SendEvent SelectionNotify
    mov     eax, [rbx + 12]
    mov     [r15 + 4], eax
    mov     dword ptr [r15 + 8], 0
    mov     dword ptr [r15 + 12], 31
    mov     ecx, [rbx + 4]
    mov     [r15 + 16], ecx
    mov     [r15 + 20], eax
    mov     eax, [rbx + 16]
    mov     [r15 + 24], eax
    mov     [r15 + 28], r13d
    mov     [r15 + 32], r12d
    xor     eax, eax
    mov     [r15 + 36], rax
    SENT    11
    pop     r13
    pop     r12
    jmp     room

// ========================================================================
// What is on screen: `disp` lists emojis, `rows` lays them out.
// A row is { u16 first emoji index, u8 count, u8 title or ROW_EMOJI, u32 y }.
rebuild:
    mov     dword ptr [n_rows], 0
    mov     dword ptr [n_disp], 0
    mov     dword ptr [total_h], 0
    mov     dword ptr [sel], 0
    mov     dword ptr [hover], -1
    mov     dword ptr [scroll], 0
    mov     byte ptr [dirty], 1
    cmp     dword ptr [query_len], 0
    jne     search

    push    rbx
    push    r12
    xor     edi, edi
    call    add_title
    mov     ecx, [n_recent]
    mov     eax, COLS * 2
    cmp     ecx, eax
    cmova   ecx, eax
    mov     [n_disp], ecx
    lea     rsi, [recent]
    lea     rdi, [disp]
    rep movsw
    xor     edi, edi
    call    add_rows
    mov     ebx, 1
1:  mov     edi, ebx
    call    add_title
    mov     r12d, [n_disp]
    movzx   eax, word ptr [cat_start + rbx * 2]
    movzx   edx, word ptr [cat_start + rbx * 2 + 2]
    mov     ecx, r12d
2:  mov     [disp + rcx * 2], ax
    inc     ecx
    inc     eax
    cmp     eax, edx
    jb      2b
    mov     [n_disp], ecx
    mov     edi, r12d
    call    add_rows
    inc     ebx
    cmp     ebx, N_CATS
    jb      1b
    pop     r12
    pop     rbx
    ret

// edi = title
add_title:
    mov     eax, [n_rows]
    cmp     edi, TITLE_SEARCH
    je      1f
    mov     [cat_row + rdi * 2], ax
1:  shl     edi, 24
    mov     [rows + rax * 8], edi
    mov     ecx, [total_h]
    mov     [rows + rax * 8 + 4], ecx
    add     dword ptr [total_h], TITLE_H
    inc     dword ptr [n_rows]
    ret

// Lay out disp[edi .. n_disp].
add_rows:
    mov     eax, [n_rows]
    mov     edx, [total_h]
1:  mov     ecx, [n_disp]
    sub     ecx, edi
    jbe     2f
    cmp     ecx, COLS
    jbe     3f
    mov     ecx, COLS
3:  mov     [rows + rax * 8], di
    mov     [rows + rax * 8 + 2], cl
    mov     byte ptr [rows + rax * 8 + 3], ROW_EMOJI
    mov     [rows + rax * 8 + 4], edx
    add     edx, ROW_H
    inc     eax
    add     edi, ecx
    jmp     1b
2:  mov     [n_rows], eax
    mov     [total_h], edx
    ret

// Find every emoji whose name or tags contain the query, most used first.
// Compares 16 positions at a time on the query's first and last byte, and
// checks the bytes between only where both match.
search:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    rbp
    mov     ecx, [query_len]
1:  cmp     byte ptr [query + rcx - 1], 0x20 // never empty: no leading spaces
    jne     2f
    dec     ecx
    jmp     1b
2:  mov     r12d, ecx                   // needle length
    xor     edx, edx
1:  movzx   eax, byte ptr [query + rdx]
    lea     r8d, [eax - 'A']
    cmp     r8d, 26
    jae     2f
    or      eax, 0x20
2:  mov     [needle + rdx], al
    inc     edx
    cmp     edx, ecx
    jb      1b

    movzx   eax, byte ptr [needle]
    imul    eax, eax, 0x01010101
    movd    xmm0, eax
    pshufd  xmm0, xmm0, 0
    movzx   eax, byte ptr [needle + r12 - 1]
    imul    eax, eax, 0x01010101
    movd    xmm1, eax
    pshufd  xmm1, xmm1, 0
    xor     ebp, ebp                    // emoji the scan is in
    xor     r13d, r13d                  // hits
    xor     r8d, r8d                    // position
.Lscan:
    movdqu  xmm2, [hay + r8]
    movdqu  xmm3, [hay + r8 + r12 - 1]
    pcmpeqb xmm2, xmm0
    pcmpeqb xmm3, xmm1
    pand    xmm2, xmm3
    pmovmskb ebx, xmm2
.Lcandidate:
    test    ebx, ebx
    jz      .Lscan_next
    bsf     ecx, ebx
    lea     eax, [ebx - 1]
    and     ebx, eax
    lea     r9, [r8 + rcx]
    mov     edx, r12d
1:  dec     edx
    jle     2f
    mov     al, [needle + rdx]
    cmp     al, [hay + r9 + rdx]
    je      1b
    jmp     .Lcandidate
2:  cmp     r9d, [hay_off + rbp * 4]    // this emoji already matched
    jb      .Lcandidate
1:  inc     ebp
    cmp     r9d, [hay_off + rbp * 4]
    jae     1b
    lea     eax, [ebp - 1]
    mov     [disp + r13 * 2], ax
    inc     r13d
    jmp     .Lcandidate
.Lscan_next:
    add     r8d, 16
    cmp     r8d, offset hay_len
    jb      .Lscan

    mov     [n_disp], r13d
    // Stable insertion sort. Nearly everything has a count of zero and stays.
    mov     ebx, 1
.Lsort:
    cmp     ebx, r13d
    jae     .Lsorted
    movzx   eax, word ptr [disp + rbx * 2]
    mov     edx, [counts + rax * 4]
    mov     ecx, ebx
1:  movzx   esi, word ptr [disp + rcx * 2 - 2]
    cmp     [counts + rsi * 4], edx
    jae     2f
    mov     [disp + rcx * 2], si
    dec     ecx
    jnz     1b
2:  mov     [disp + rcx * 2], ax
    inc     ebx
    jmp     .Lsort
.Lsorted:
    mov     edi, TITLE_SEARCH
    call    add_title
    xor     edi, edi
    call    add_rows
    pop     rbp
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

// ========================================================================
// Drawing. Always the whole window, always into `back`.

// edi = x, esi = y, edx = width, ecx = height, r8d = colour
fill:
    XREQ    op_render, 26, 7            // FillRectangles
    mov     dword ptr [r15 + 4], 1      // Src
    XID     eax, R_PBACK
    mov     [r15 + 8], eax
    mov     rax, [pal]
    mov     rax, [rax + r8 * 8]
    mov     [r15 + 12], rax
    mov     [r15 + 20], di
    mov     [r15 + 22], si
    mov     [r15 + 24], dx
    mov     [r15 + 26], cx
    SENT    7
    jmp     room

// edi = shape, esi = x, edx = y, ecx = colour
shape:
    mov     [shape_id], dil
    mov     edi, F_SHAPE
    lea     r8, [shape_id]
    mov     r9d, 1
    // fall through

// edi = font, esi = x, edx = baseline, ecx = colour, r8 = text, r9d = length
text:
    test    r9d, r9d
    jz      1f
    mov     [r15 + 32], si
    mov     [r15 + 34], dx
    XID     eax, R_COLOUR
    add     eax, ecx
    mov     [r15 + 8], eax
    XID     eax, R_PBACK
    mov     [r15 + 12], eax
    XID     eax, R_FONT
    add     eax, edi
    mov     [r15 + 20], eax
    mov     dword ptr [r15 + 4], 3      // Over
    mov     dword ptr [r15 + 16], 0
    mov     dword ptr [r15 + 24], 0
    mov     [r15 + 28], r9d
    lea     eax, [r9d + 39]
    shr     eax, 2
    lea     r10, [r15 + rax * 4]
    shl     eax, 16
    movzx   ecx, byte ptr [op_render]
    or      eax, ecx
    or      eax, 23 << 8                // CompositeGlyphs8
    mov     [r15], eax
    mov     rsi, r8
    lea     rdi, [r15 + 36]
    mov     ecx, r9d
    rep movsb
    mov     r15, r10
    inc     dword ptr [seq]
    jmp     room
1:  ret

// edi = emoji, esi = x, edx = y
emoji:
    mov     [r15 + 28], si
    mov     [r15 + 30], dx
    call    atlas_xy
    mov     [r15 + 20], eax
    XREQ    op_render, 8, 9             // Composite
    mov     dword ptr [r15 + 4], 3      // Over
    XID     eax, R_PATLAS
    mov     [r15 + 8], eax
    mov     dword ptr [r15 + 12], 0
    XID     eax, R_PBACK
    mov     [r15 + 16], eax
    mov     dword ptr [r15 + 24], 0
    mov     dword ptr [r15 + 32], EMOJI_W | (EMOJI_H << 16)
    SENT    9
    jmp     room

.macro FILL x, y, w, h, colour
    mov     edi, \x
    mov     esi, \y
    mov     edx, \w
    mov     ecx, \h
    mov     r8d, \colour
    call    fill
.endm

.macro SHAPE id, x, y, colour
    mov     edi, \id
    mov     esi, \x
    mov     edx, \y
    mov     ecx, \colour
    call    shape
.endm

draw:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    FILL    0, 0, WIN_W, WIN_H, C_BG

    // Rows may stick out of the view. The header and footer paint over that.
    xor     ebx, ebx
.Lrow:
    cmp     ebx, [n_rows]
    jae     .Lrows_done
    mov     r12d, [rows + rbx * 8 + 4]
    sub     r12d, [scroll]
    cmp     r12d, VIEW_H
    jge     .Lrows_done
    cmp     r12d, -ROW_H
    jle     .Lrow_next
    add     r12d, VIEW_Y
    movzx   eax, byte ptr [rows + rbx * 8 + 3]
    cmp     eax, ROW_EMOJI
    je      .Lemoji_row
    call    title_text                  // r8 = text, r9d = length
    mov     edi, F_BODY
    mov     esi, 19
    lea     edx, [r12 + 29]
    mov     ecx, C_DIM
    call    text
    jmp     .Lrow_next
.Lemoji_row:
    movzx   r13d, word ptr [rows + rbx * 8]
    movzx   r14d, byte ptr [rows + rbx * 8 + 2]
    mov     ebp, GRID_X
.Lcell:
    mov     ecx, C_SEL
    cmp     r13d, [sel]
    je      1f
    mov     ecx, C_HOVER
    cmp     r13d, [hover]
    jne     2f
1:  mov     edi, S_CELL
    mov     esi, ebp
    lea     edx, [r12 + 2]
    call    shape
2:  movzx   edi, word ptr [disp + r13 * 2]
    lea     esi, [rbp + (CELL_W - EMOJI_W) / 2]
    lea     edx, [r12 + (ROW_H - EMOJI_H) / 2]
    call    emoji
    inc     r13d
    add     ebp, CELL_W
    dec     r14d
    jnz     .Lcell
.Lrow_next:
    inc     ebx
    jmp     .Lrow
.Lrows_done:

    mov     eax, [total_h]              // scroll position
    cmp     eax, VIEW_H
    jle     1f
    mov     ecx, eax
    mov     eax, [scroll]
    imul    eax, eax, VIEW_H
    xor     edx, edx
    div     ecx
    lea     esi, [eax + VIEW_Y]
    mov     eax, VIEW_H * VIEW_H
    xor     edx, edx
    div     ecx
    mov     ecx, 24
    cmp     eax, ecx
    cmova   ecx, eax
    mov     eax, FOOT_Y - 2             // the minimum size must not poke out
    sub     eax, ecx
    cmp     esi, eax
    cmova   esi, eax
    mov     edi, WIN_W - 7
    mov     edx, 4
    mov     r8d, C_THUMB
    call    fill
1:
    // header
    FILL    0, 0, WIN_W, VIEW_Y, C_BG
    FILL    0, (VIEW_Y - 1), WIN_W, 1, C_LINE
    SHAPE   S_ENTRY, ENTRY_X, ENTRY_Y, C_ENTRY
    SHAPE   S_RING, ENTRY_X, ENTRY_Y, C_ACCENT
    SHAPE   S_SEARCH, (ENTRY_X + 10), (ENTRY_Y + 10), C_TEXT
    mov     r9d, [query_len]
    lea     r8, [query]
    mov     ecx, C_TEXT
    test    r9d, r9d
    jnz     1f
    lea     r8, [placeholder]
    mov     r9d, offset placeholder_len
    mov     ecx, C_DIM
1:  mov     edi, F_BODY
    mov     esi, ENTRY_X + 34
    mov     edx, ENTRY_Y + 23
    call    text
    xor     eax, eax
    mov     edi, ENTRY_X + 33           // caret after the query
2:  cmp     eax, [query_len]
    jae     3f
    movzx   ecx, byte ptr [query + rax]
    movzx   ecx, byte ptr [width0 + rcx]
    add     edi, ecx
    inc     eax
    jmp     2b
3:  mov     esi, ENTRY_Y + 9
    mov     edx, 1
    mov     ecx, 18
    mov     r8d, C_TEXT
    call    fill

    mov     r12d, -1
    cmp     dword ptr [query_len], 0
    jne     1f
    call    active_category
    mov     r12d, eax
    imul    esi, eax, NAV_DX
    add     esi, NAV_X + (NAV_DX - NAV_SIZE) / 2
    mov     edi, S_NAV
    mov     edx, NAV_Y
    mov     ecx, C_NAVSEL
    call    shape
1:  xor     ebx, ebx
2:  lea     edi, [ebx + S_ICONS]
    imul    esi, ebx, NAV_DX
    add     esi, NAV_X + (NAV_DX - 20) / 2
    mov     edx, NAV_Y + (NAV_SIZE - 20) / 2
    mov     ecx, C_DIM
    mov     eax, C_TEXT
    cmp     ebx, r12d
    cmove   ecx, eax
    call    shape
    inc     ebx
    cmp     ebx, N_CATS
    jb      2b

    // footer
    FILL    0, FOOT_Y, WIN_W, (WIN_H - FOOT_Y), C_BG
    FILL    0, FOOT_Y, WIN_W, 1, C_LINE
    mov     eax, [hover]
    test    eax, eax
    jns     1f
    mov     eax, [sel]
1:  cmp     eax, [n_disp]
    jae     2f
    movzx   ebx, word ptr [disp + rax * 2]
    mov     edi, ebx
    mov     esi, 19
    mov     edx, FOOT_Y + 18
    call    emoji
    mov     eax, [name_off + rbx * 4]
    mov     r9d, [name_off + rbx * 4 + 4]
    sub     r9d, eax
    lea     r8, [name + rax]
    mov     edi, F_BOLD
    mov     esi, 66
    mov     edx, FOOT_Y + 39
    mov     ecx, C_TEXT
    call    text
2:
    // the last four picked with Shift, right-aligned
    mov     ebx, [n_append]
    test    ebx, ebx
    jz      .Lno_append
    mov     r12d, ebx
    mov     eax, 4
    cmp     r12d, eax
    cmova   r12d, eax                   // shown
    sub     ebx, r12d                   // hidden, also index of the first shown
    imul    ebp, r12d, -(EMOJI_W + 2)
    add     ebp, WIN_W - 12
    lea     edi, [rbp - 40]
    mov     esi, FOOT_Y + 1
    mov     edx, WIN_W
    sub     edx, edi
    mov     ecx, WIN_H - FOOT_Y - 1
    mov     r8d, C_BG
    call    fill
    test    ebx, ebx
    jz      1f
    mov     eax, ebx                    // "+N", at most two digits
    xor     edx, edx
    mov     ecx, 10
    div     ecx
    mov     byte ptr [hidden_text], '+'
    lea     r9d, [eax + '0']
    lea     ecx, [edx + '0']
    lea     r8, [hidden_text]
    test    eax, eax
    jz      4f
    mov     [r8 + 1], r9b
    mov     [r8 + 2], cl
    mov     r9d, 3
    jmp     5f
4:  mov     [r8 + 1], cl
    mov     r9d, 2
5:  mov     edi, F_BODY
    lea     esi, [rbp - 32]
    mov     edx, FOOT_Y + 39
    mov     ecx, C_DIM
    call    text
1:  movzx   edi, word ptr [append + rbx * 2]
    mov     esi, ebp
    mov     edx, FOOT_Y + 18
    call    emoji
    add     ebp, EMOJI_W + 2
    inc     ebx
    dec     r12d
    jnz     1b
.Lno_append:
    FILL    0, 0, WIN_W, 1, C_BORDER
    FILL    0, (WIN_H - 1), WIN_W, 1, C_BORDER
    FILL    0, 0, 1, WIN_H, C_BORDER
    FILL    (WIN_W - 1), 0, 1, WIN_H, C_BORDER
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

// eax = title. r8 = text, r9d = length.
title_text:
    cmp     eax, TITLE_SEARCH
    je      1f
    mov     r8, [titles + rax * 8]
    movzx   r9d, byte ptr [r8]
    inc     r8
    ret
1:  lea     rdi, [title_buf]
    mov     r8, rdi
    lea     rsi, [found_prefix]
    lea     rdx, [none_prefix]
    cmp     dword ptr [n_disp], 0
    cmove   rsi, rdx
    call    append_str
    lea     rsi, [query]
    mov     ecx, [query_len]
    rep movsb
    mov     byte ptr [rdi], CH_RQUOTE
    lea     r9d, [edi + 1]
    sub     r9d, r8d
    ret

// ========================================================================
// State file: "T<tone>", then "<count> <emoji>" lines, most recent first.

// Fill `path` with the state file. eax = 0 if there is no home directory.
state_path:
    lea     rdi, [env_data]
    mov     esi, 14
    call    getenv
    lea     rdx, [state_file]
    test    rax, rax
    jz      1f
    cmp     byte ptr [rax], '/'         // relative paths are invalid here
    je      2f
1:  lea     rdi, [env_home]
    mov     esi, 5
    call    getenv
    lea     rdx, [home_state_file]
    test    rax, rax
    jz      3f
2:  mov     rsi, rax
    lea     rdi, [path]
    call    append_str
    mov     rsi, rdx
    call    append_str
    mov     eax, 1
3:  ret

load_state:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    rbp
    call    state_path
    test    eax, eax
    jz      .Lload_done
    lea     rdi, [path]
    lea     rsi, [filebuf]
    call    read_file
    test    eax, eax
    jle     .Lload_done
    lea     rbx, [filebuf]
    lea     r12, [rbx + rax]
    mov     byte ptr [r12], 10          // read_file leaves one byte spare
.Lline:
    cmp     rbx, r12
    jae     .Lload_done
    mov     r13, rbx                    // find the end of the line
1:  cmp     byte ptr [r13], 10
    je      2f
    inc     r13
    jmp     1b
2:  cmp     byte ptr [rbx], 'T'
    jne     3f
    movzx   eax, byte ptr [rbx + 1]
    sub     eax, '0'
    cmp     eax, 5
    ja      .Lline_done
    mov     [tone], eax
    jmp     .Lline_done
3:  xor     r14d, r14d                  // count
1:  movzx   eax, byte ptr [rbx]
    inc     rbx
    cmp     eax, 0x20
    je      2f
    sub     eax, '0'
    cmp     eax, 9
    ja      .Lline_done
    imul    r14d, r14d, 10
    add     r14d, eax
    jmp     1b
2:  mov     rdx, r13
    sub     rdx, rbx                    // emoji length
    jle     .Lline_done
    xor     ebp, ebp
.Lfind:
    mov     esi, [str_off + rbp * 4]
    mov     ecx, [str_off + rbp * 4 + 4]
    sub     ecx, esi
    cmp     ecx, edx
    jne     4f
    lea     rsi, [str + rsi]
    mov     rdi, rbx
    repe cmpsb
    je      5f
4:  inc     ebp
    cmp     ebp, N_EMOJI
    jb      .Lfind
    jmp     .Lline_done
5:  xor     ecx, ecx                    // ignore duplicates
6:  cmp     ecx, [n_recent]
    jae     7f
    cmp     [recent + rcx * 2], bp
    je      .Lline_done
    inc     ecx
    jmp     6b
7:  mov     [recent + rcx * 2], bp
    inc     dword ptr [n_recent]
    mov     [counts + rbp * 4], r14d
.Lline_done:
    lea     rbx, [r13 + 1]
    jmp     .Lline
.Lload_done:
    cmp     dword ptr [n_recent], 0
    jne     1f
    mov     dword ptr [n_recent], N_DEFAULT
    lea     rsi, [default_recent]
    lea     rdi, [recent]
    mov     ecx, N_DEFAULT
    rep movsw
1:  pop     rbp
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

save_state:
    push    rbx
    push    r12
    call    state_path
    test    eax, eax
    jz      .Lsave_done
    lea     rsi, [path]                 // path_tmp = path + "~"
    lea     rdi, [path_tmp]
    call    append_str
    mov     word ptr [rdi], 0x7e

    lea     rdi, [filebuf]
    mov     al, 'T'
    stosb
    mov     eax, [tone]
    add     eax, 0x0a30                 // digit, newline
    stosw
    xor     ebx, ebx
1:  cmp     ebx, [n_recent]
    jae     4f
    lea     rax, [filebuf + FILE_SIZE - STR_MAX - 16]
    cmp     rdi, rax
    ja      4f
    movzx   r12d, word ptr [recent + rbx * 2]
    mov     eax, [counts + r12 * 4]
    mov     ecx, 10
    xor     esi, esi
2:  xor     edx, edx                    // decimal digits, last one first
    div     ecx
    add     edx, '0'
    push    rdx
    inc     esi
    test    eax, eax
    jnz     2b
3:  pop     rax
    stosb
    dec     esi
    jnz     3b
    mov     al, 0x20
    stosb
    mov     esi, [str_off + r12 * 4]
    mov     ecx, [str_off + r12 * 4 + 4]
    sub     ecx, esi
    lea     rsi, [str + rsi]
    rep movsb
    mov     al, 10
    stosb
    inc     ebx
    jmp     1b
4:  mov     r12, rdi

    // Create the directory on first use, then replace the file in one step.
    lea     rdi, [path]
    call    find_dir
    push    rax
    mov     byte ptr [rax], 0
    lea     rdi, [path]
    mov     esi, 0700
    OS      SYS_mkdir
    pop     rax
    mov     byte ptr [rax], '/'
    lea     rdi, [path_tmp]
    mov     esi, 0x80241                // write, create, truncate, close-on-exec
    mov     edx, 0600
    OS      SYS_open
    test    eax, eax
    js      .Lsave_failed
    mov     ebx, eax
    mov     edi, eax
    lea     rsi, [filebuf]
    mov     rdx, r12
    sub     rdx, rsi
    OS      SYS_write
    lea     rcx, [filebuf]
    add     rax, rcx
    push    rax
    mov     edi, ebx
    OS      SYS_close
    pop     rax
    cmp     rax, r12                    // a short write must not replace good data
    jne     .Lsave_failed
    lea     rdi, [path_tmp]
    lea     rsi, [path]
    OS      SYS_rename
    test    eax, eax
    jns     .Lsave_done
.Lsave_failed:
    lea     rsi, [msg_save]
    mov     edx, offset msg_save_len
    call    warn
.Lsave_done:
    pop     r12
    pop     rbx
    ret

// rdi = path. rax = its last slash.
find_dir:
    xor     eax, eax
1:  mov     cl, [rdi]
    test    cl, cl
    jz      2f
    cmp     cl, '/'
    cmove   rax, rdi
    inc     rdi
    jmp     1b
2:  ret

text_end:

// ========================================================================
.section .hot, "aw"                     // strings and tables, locked in RAM
.balign 4096
hot_start:
.balign 8
fonts:      .quad font0, font1, font2, font_end
titles:     .quad title0, title1, title2, title3, title4, title5, title6, title7, title8
pal_light:  .incbin "pal_light.bin"
pal_dark:   .incbin "pal_dark.bin"
str_off:    .incbin "str_off.bin"
name_off:   .incbin "name_off.bin"
hay_off:    .incbin "hay_off.bin"
tone_base:  .incbin "tone_base.bin"
cat_start:  .incbin "cat_start.bin"
default_recent: .incbin "default_recent.bin"
width0:     .incbin "width0.bin"
hay:        .incbin "hay.bin"
.equ hay_len, . - hay
            .zero MAX_QUERY + 16        // the scan reads past the last match
str:        .incbin "str.bin"
name:       .incbin "name.bin"
#include "titles.inc"
found_prefix: .ascii "Results for "
            .byte CH_LQUOTE, 0
none_prefix: .ascii "No matches for "
            .byte CH_LQUOTE, 0
placeholder: .ascii "Search emoji"
.equ placeholder_len, . - placeholder
us_letters: .ascii "qwertyuiop\0\0\0\0asdfghjkl\0\0\0\0\0zxcvbnm" // keycodes 24 to 58
.equ us_letters_len, . - us_letters
lock_masks: .byte 0, 0x02, 0x10, 0x12   // Caps Lock, Num Lock

sock_addr:  .short 1                    // AF_UNIX
sock_path:  .ascii "/tmp/.X11-unix/X"
.equ sock_prefix_len, . - sock_path
            .zero 108 - sock_prefix_len
cookie_name: .asciz "MIT-MAGIC-COOKIE-1"
            .zero 4
default_key: .asciz "ctrl+super+space"
            .zero 4
env_display: .ascii "DISPLAY="
env_xauth:  .ascii "XAUTHORITY="
env_home:   .ascii "HOME="
env_data:   .ascii "XDG_DATA_HOME="
xauth_file: .asciz "/.Xauthority"
home_state_file: .ascii "/.local/share"
state_file: .asciz "/emote-asm/state"
ext_render: .ascii "RENDER"
ext_xtest:  .ascii "XTEST"
ext_randr:  .ascii "RANDR"
wm_class:   .asciz "emote-asm"
            .asciz "Emote"

.macro COUNTED text
    .byte 9f - 8f
8:  .ascii "\text"
9:
.endm
atom_names:                             // same order as `atoms`
    COUNTED "CLIPBOARD"
    COUNTED "TARGETS"
    COUNTED "UTF8_STRING"
    COUNTED "text/plain;charset=utf-8"
    COUNTED "text/plain"
    COUNTED "_NET_WM_WINDOW_TYPE"
    COUNTED "_NET_WM_WINDOW_TYPE_UTILITY"
    .byte 0

.macro MESSAGE name, text
\name: .ascii "emote-asm: \text\n"
.equ \name\()_len, . - \name
.endm
MESSAGE msg_usage, "usage: emote-asm [--dark | --light] [SHORTCUT]...\n  A shortcut is modifiers and a key, for example ctrl+super+space or ctrl+alt+e."
MESSAGE msg_mlock, "could not lock memory, opening may be slow when the computer is swapping"
MESSAGE msg_display, "cannot connect to the X display"
MESSAGE msg_depth, "needs a 24-bit X display"
MESSAGE msg_render, "the X server has no RENDER extension"
MESSAGE msg_taken, "another program already uses this shortcut"
MESSAGE msg_no_key, "the keyboard layout has no such key"
MESSAGE msg_gone, "lost the connection to the X display"
MESSAGE msg_save, "could not save recent emojis"
msg_error:  .ascii "emote-asm: X error "
msg_error_code: .ascii "000 for request "
msg_error_op: .ascii "000\n"
.equ msg_error_len, . - msg_error
hot_end:

.section .rodata                        // read once at startup
font0:      .incbin "font0.bin"
font1:      .incbin "font1.bin"
font2:      .incbin "font2.bin"
font_end:
.balign 4096
pixels:     .incbin "pixels.bin"
.balign 4096
pixels_end:

.bss
.balign 4096
bss_start:
envp:       .skip 8
pal:        .skip 8
xfd:        .skip 4
idbase:     .skip 4
root:       .skip 4
seq:        .skip 4
seq_monitors: .skip 4
seq_keymap: .skip 4
seq_grab:   .skip 4
n_errors:   .skip 4
fmt_a8:     .skip 4
fmt_rgb24:  .skip 4
fmt_argb32: .skip 4
atoms:
atom_clipboard: .skip 4
atom_targets: .skip 4                   // these four are also the TARGETS reply
atom_utf8:  .skip 4
atom_plain_utf8: .skip 4
atom_plain: .skip 4
atom_window_type: .skip 4
atom_utility: .skip 4
kc_ctrl:    .skip 4
kc_v:       .skip 4
n_keys:     .skip 4
key_sym:    .skip 4 * MAX_KEYS
key_mods:   .skip MAX_KEYS
key_code:   .skip MAX_KEYS
held_key:   .skip 4
held_time:  .skip 4
n_mons:     .skip 4
mons:       .skip 16 * MAX_MONS         // x, y, width, height
display_len: .skip 4
display_no: .skip 8
pollfd:     .skip 8
in_len:     .skip 4
query_len:  .skip 4
n_rows:     .skip 4
n_disp:     .skip 4
total_h:    .skip 4
scroll:     .skip 4
sel:        .skip 4
hover:      .skip 4
press_hit:  .skip 4
tone:       .skip 4
n_recent:   .skip 4
n_append:   .skip 4
append_len: .skip 4
clip_len:   .skip 4
visible:    .skip 1
dirty:      .skip 1
state_dirty: .skip 1
ungrab_due: .skip 1
op_render:  .skip 1
op_xtest:   .skip 1
op_randr:   .skip 1
ev_randr:   .skip 1
shape_id:   .skip 1
hidden_text: .skip 4
query:      .skip MAX_QUERY + 4
needle:     .skip MAX_QUERY + 4
title_buf:  .skip MAX_QUERY + 32
.balign 8
cat_row:    .skip 2 * N_CATS
append:     .skip 2 * (MAX_APPEND + 2)
append_buf: .skip CLIP_SIZE
clip:       .skip CLIP_SIZE
.balign 8
keymap:     .skip 8 * 256
rows:       .skip 8 * MAX_ROWS
disp:       .skip 2 * (N_EMOJI + 2 * COLS + 2)
recent:     .skip 2 * (N_EMOJI + 2)
.balign 8
counts:     .skip 4 * N_EMOJI
.balign 64
outbuf:     .skip OUT_SIZE
inbuf:      .skip IN_SIZE
bss_end:
path:       .skip 4352                  // only used when loading and saving
path_tmp:   .skip 4352
filebuf:    .skip FILE_SIZE

.section .note.GNU-stack, "", @progbits
